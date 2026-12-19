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

        /// ⌘ ⌃ ⌥ ⇧, the modifiers a shortcut can have, as Carbon writes them.
        static let modifierMask = UInt32(cmdKey | controlKey | optionKey | shiftKey)

        /// From a key press, as AppKit gives it.
        init(keyCode: UInt32, modifiers: UInt32) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }

        init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
            var modifiers = 0
            if flags.contains(.command) { modifiers |= cmdKey }
            if flags.contains(.control) { modifiers |= controlKey }
            if flags.contains(.option) { modifiers |= optionKey }
            if flags.contains(.shift) { modifiers |= shiftKey }
            self.init(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers))
        }

        var displayString: String {
            Self.modifierSymbols(modifiers) + Self.keyName(keyCode)
        }

        /// ⌃⌥⇧⌘, in the order macOS shows them.
        static func modifierSymbols(_ modifiers: UInt32) -> String {
            var text = ""
            if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
            return text
        }

        static func keyName(_ code: UInt32) -> String {
            let named: [Int: String] = [
                kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
                kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
                kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
                kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
                kVK_F19: "F19", kVK_F20: "F20"
            ]
            if let name = named[Int(code)] { return name }
            // What the key types on this Mac's keyboard layout, so ⌃⌥A reads right on AZERTY too.
            if let entry = PilotKeyCombo.currentLayoutMap().first(where: { $0.value == Int(code) })
                ?? PilotKeyCombo.ansiCharacters.first(where: { $0.value == Int(code) }) {
                return String(entry.key).uppercased()
            }
            return "Key \(code)"
        }

        // MARK: Which shortcuts can open Skyfall

        /// Why a shortcut can't open and close Skyfall.
        enum Refusal: Equatable, Sendable {
            /// Esc, or a modifier key on its own.
            case notAKey
            /// Needs ⌘, ⌃ or ⌥.
            case needsModifier
            /// ⌘Space is Spotlight's.
            case spotlight
            /// One of macOS's own shortcuts, from Keyboard Shortcuts in System Settings, or the app switcher.
            case system

            func message(_ shortcut: String) -> String {
                switch self {
                case .notAKey: "Press a key along with ⌘, ⌃ or ⌥, or a function key."
                case .needsModifier: "\(shortcut) needs ⌘, ⌃ or ⌥ too, or it would fire as you type."
                case .spotlight: "⌘Space opens Spotlight. Try ⌃⌥Space instead."
                case .system: "\(shortcut) is one of macOS's own shortcuts. Try another."
                }
            }
        }

        /// Keys that type something: letters, digits, punctuation and the keypad.
        static let characterKeys: Set<Int> = Set(PilotKeyCombo.ansiCharacters.values).union([
            kVK_ISO_Section, kVK_JIS_Yen, kVK_JIS_Underscore, kVK_JIS_KeypadComma,
            kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadClear,
            kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals,
            kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
            kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9
        ])

        /// Keys that are only modifiers, which can't be a shortcut's key.
        static let modifierKeys: Set<Int> = [
            kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
            kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function
        ]

        /// Why this shortcut can't open Skyfall, or nil if it can. `reserved` is macOS's own
        /// shortcuts that are turned on; macOS takes those before Skyfall would see them.
        func refusal(reserved: [Shortcut] = Shortcut.systemShortcuts()) -> Refusal? {
            let code = Int(keyCode), held = modifiers & Self.modifierMask
            let command = UInt32(cmdKey), shift = UInt32(shiftKey), option = UInt32(optionKey)
            if code == kVK_Escape || Self.modifierKeys.contains(code) { return .notAKey }
            // A function key works on its own, as F5 does.
            if held & UInt32(cmdKey | controlKey | optionKey) == 0, !Self.functionKeys.contains(code) { return .needsModifier }
            if code == kVK_Space, held == command { return .spotlight }
            if reserved.contains(where: { $0.keyCode == keyCode && $0.modifiers & Self.modifierMask == held }) { return .system }
            // The app switcher isn't in the list macOS gives.
            if code == kVK_Tab, held & ~shift == command { return .system }
            return nil
        }

        /// What taking this shortcut costs, when it's allowed but other apps lose something. ⌘1 or ⌘K are
        /// fine, as in other launcher apps, but then they open Skyfall everywhere.
        var caution: String? {
            let code = Int(keyCode), held = modifiers & Self.modifierMask
            let command = UInt32(cmdKey), shift = UInt32(shiftKey), option = UInt32(optionKey)
            guard Self.characterKeys.contains(code) else { return nil }
            if held & ~shift == command { return "\(displayString) now opens Skyfall in every app, so apps won't get \(displayString) any more." }
            if held & ~shift == option { return "\(displayString) now opens Skyfall, so it won't type its character any more." }
            return nil
        }

        /// F1 to F20, which can open Skyfall without ⌘, ⌃ or ⌥.
        static let functionKeys: Set<Int> = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
        ]

        /// macOS's own shortcuts that are turned on, such as Spotlight's and the screenshot keys.
        static func systemShortcuts() -> [Shortcut] {
            var list: Unmanaged<CFArray>?
            guard CopySymbolicHotKeys(&list) == noErr, let array = list?.takeRetainedValue() as? [[String: Any]] else { return [] }
            return array.compactMap { entry in
                guard (entry["kHISymbolicHotKeyEnabled"] as? Bool) == true,
                      let code = (entry["kHISymbolicHotKeyCode"] as? NSNumber)?.uint32Value, code < 0xFFFF,
                      let modifiers = (entry["kHISymbolicHotKeyModifiers"] as? NSNumber)?.uint32Value else { return nil }
                return Shortcut(keyCode: code, modifiers: modifiers)
            }
        }
    }

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var pressed: (() -> Void)?
    private var released: (() -> Void)?
    nonisolated(unsafe) private static var current: PilotHotKey?

    /// Registers the shortcut in place of any earlier one. False when macOS won't have it; with
    /// `exclusive`, also when another app has it already.
    @discardableResult
    func register(_ shortcut: Shortcut, exclusive: Bool = false, pressed: @escaping () -> Void, released: @escaping () -> Void) -> Bool {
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
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(),
                                         exclusive ? OptionBits(kEventHotKeyExclusive) : 0, &hotKeyRef)
        guard status == noErr, hotKeyRef != nil else {
            NSLog("Skyfall: couldn't register the shortcut \(shortcut.displayString) (\(status))")
            unregister()
            return false
        }
        return true
    }

    var isRegistered: Bool { hotKeyRef != nil }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
        pressed = nil
        released = nil
    }
}
