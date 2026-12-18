import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Decides when mouse movement is really the user's hand: a few points of travel within one
/// continuous movement. Works from how far the mouse itself moved, not from where the pointer is,
/// because Pilot moves the pointer too.
struct PilotHandMovement {
    /// Travel (in points) that counts. Small enough to feel instant, big enough for a bumped desk.
    var threshold: CGFloat = 6
    /// A gap this long means the last movement ended.
    static let restGap: TimeInterval = 0.25

    private var travelled = CGVector.zero
    private var lastMoveAt: TimeInterval = -.infinity
    private var beganAt: TimeInterval = -.infinity
    /// The hand was already moving when the task began; that movement isn't a "stop".
    private var leftover = false
    private var followsPilot = false

    /// A task started.
    mutating func begin(at time: TimeInterval) {
        self = PilotHandMovement(threshold: threshold)
        beganAt = time
    }

    /// Pilot moved or clicked the pointer. The system adds a jump of the pointer to the next
    /// real movement it reports, so that one can't be taken at face value.
    mutating func pilotActed() {
        followsPilot = true
        leftover = false
    }

    /// The mouse moved by this much. Returns whether the user has taken over.
    mutating func moved(dx: CGFloat, dy: CGFloat, at time: TimeInterval) -> Bool {
        if time - lastMoveAt > Self.restGap {
            travelled = .zero
            leftover = !followsPilot && time - beganAt < Self.restGap
        }
        lastMoveAt = time
        var dx = dx, dy = dy
        let length = hypot(dx, dy)
        if followsPilot, length > 2 {
            dx *= 2 / length
            dy *= 2 / length
        }
        followsPilot = false
        if leftover { return false }
        travelled.dx += dx
        travelled.dy += dy
        return hypot(travelled.dx, travelled.dy) >= threshold
    }
}

/// Watches the user's own mouse and keyboard while a task runs. Moving the mouse takes over at
/// any moment, whichever cursor Pilot is using; clicking, scrolling and typing take over while
/// Pilot is acting. Input tagged by `PilotInput` is Pilot's own. Escape twice stops too.
@MainActor
final class PilotTakeoverMonitor {
    enum Signal: Equatable {
        case moved
        case takeover
        case escape
        case escapeTwice
    }

    var onSignal: ((Signal) -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var lastEscapeAt: Date = .distantPast
    private var lastPilotEventAt: Date = .distantPast
    private var hand = PilotHandMovement()
    private(set) var isRunning = false
    /// Clicks, scrolls and keys only count while Pilot is using the mouse or keyboard (and briefly
    /// after): typing in another window while it thinks shouldn't cancel the request.
    private var armedCount = 0
    private var armedUntil: Date = .distantPast

    func arm() { armedCount += 1 }

    func disarm(grace: TimeInterval = 0.6) {
        armedCount = max(0, armedCount - 1)
        armedUntil = Date().addingTimeInterval(grace)
    }

    private var isArmed: Bool { armedCount > 0 || Date() < armedUntil }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        hand.begin(at: ProcessInfo.processInfo.systemUptime)
        startTap()
        var mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        if tap == nil { mask.formUnion([.mouseMoved, .leftMouseDragged, .rightMouseDragged]) }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, local: false) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, local: true) }
            return event
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        globalMonitor = nil
        localMonitor = nil
        tapSource = nil
        tap = nil
        isRunning = false
        armedCount = 0
        armedUntil = .distantPast
    }

    /// Call when the pilot posts input, so what follows isn't mistaken for the user.
    func notePilotActivity() {
        lastPilotEventAt = Date()
        hand.pilotActed()
    }

    nonisolated static func isSynthetic(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        return cg.getIntegerValueField(.eventSourceUserData) == PilotInput.eventTag
    }

    // MARK: Movement

    /// A listen-only tap: it sees every mouse movement as it happens, over any window, with the
    /// distance the mouse itself travelled. It can't change or hold up anything.
    private func startTap() {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        // The run loop source is on the main run loop, so the callback is always on the main thread.
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    let monitor = Unmanaged<PilotTakeoverMonitor>.fromOpaque(context).takeUnretainedValue()
                    let mine = event.getIntegerValueField(.eventSourceUserData) == PilotInput.eventTag
                    let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
                    MainActor.assumeIsolated { monitor.tapped(type, mine: mine, dx: dx, dy: dy) }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        tap = port
        tapSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
    }

    private func tapped(_ type: CGEventType, mine: Bool, dx: Double, dy: Double) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        pointerMoved(mine: mine, dx: dx, dy: dy, at: ProcessInfo.processInfo.systemUptime)
    }

    /// One mouse movement, Pilot's or the user's.
    func pointerMoved(mine: Bool, dx: Double, dy: Double, at time: TimeInterval) {
        guard isRunning else { return }
        if mine {
            hand.pilotActed()
        } else if hand.moved(dx: dx, dy: dy, at: time) {
            onSignal?(.moved)
        }
    }

    // MARK: Clicks, scrolling and keys

    private func handle(_ event: NSEvent, local: Bool) {
        let mine = Self.isSynthetic(event)
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            pointerMoved(mine: mine, dx: event.deltaX, dy: event.deltaY, at: event.timestamp)
        case _ where mine:
            lastPilotEventAt = Date()
        case .keyDown:
            if event.keyCode == UInt16(kVK_Escape) {
                let now = Date()
                if now.timeIntervalSince(lastEscapeAt) < 0.6 {
                    lastEscapeAt = .distantPast
                    onSignal?(.escapeTwice)
                } else {
                    lastEscapeAt = now
                    onSignal?(.escape)
                }
                return
            }
            // Typing into Skyfall's own capsule isn't a takeover.
            if !local, isArmed { onSignal?(.takeover) }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            // Events can arrive just after our own; give them a beat.
            guard !local, isArmed, Date().timeIntervalSince(lastPilotEventAt) > 0.12 else { return }
            onSignal?(.takeover)
        default:
            break
        }
    }
}

// MARK: - Global hotkey

/// A system-wide shortcut registered with Carbon, which needs no extra permission.
@MainActor
final class PilotHotKey {
    struct Shortcut: Equatable, Codable, Sendable {
        var keyCode: UInt32
        var modifiers: UInt32

        /// ⌃⌥Space by default.
        static let `default` = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))

        var displayString: String {
            var text = ""
            if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
            return text + Self.keyName(keyCode)
        }

        static func keyName(_ code: UInt32) -> String {
            switch Int(code) {
            case kVK_Space: return "Space"
            case kVK_Return: return "↩"
            case kVK_ANSI_Period: return "."
            case kVK_ANSI_Slash: return "/"
            default:
                if let entry = PilotKeyCombo.ansiCharacters.first(where: { $0.value == Int(code) }) {
                    return String(entry.key).uppercased()
                }
                return "Key \(code)"
            }
        }
    }

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var pressed: (() -> Void)?
    private var released: (() -> Void)?
    nonisolated(unsafe) private static var current: PilotHotKey?

    func register(_ shortcut: Shortcut, pressed: @escaping () -> Void, released: @escaping () -> Void) {
        unregister()
        self.pressed = pressed
        self.released = released
        Self.current = self
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let at = GetEventTime(event)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    PilotLagLog.shortcut(at: at, down: down)
                    down ? PilotHotKey.current?.pressed?() : PilotHotKey.current?.released?()
                }
            }
            return noErr
        }, events.count, events, nil, &handlerRef)
        let id = EventHotKeyID(signature: OSType(0x4C_55_4D_4E), id: 1)
        RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
        pressed = nil
        released = nil
    }
}
