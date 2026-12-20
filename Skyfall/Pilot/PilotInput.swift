import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Synthesizes mouse and keyboard input with CoreGraphics events. Every event it posts carries
/// `PilotInput.eventTag` so the takeover monitor can tell the pilot's input from the user's.
@MainActor
final class PilotInput {
    /// Marker stored in `eventSourceUserData` on every synthetic event.
    nonisolated static let eventTag: Int64 = 0x4C_55_4D_45_4E // "LUMEN"

    /// Pointer speed in points per second; `0` means jump instantly.
    var pointerSpeed: Double = 3200
    /// Called with every pointer position the pilot moves through, so the overlay can draw its cursor.
    var onPointerMoved: ((CGPoint) -> Void)?
    /// Called after each click with the click location.
    var onClick: ((CGPoint, PilotMouseButton) -> Void)?
    /// Something worth a line in the session log.
    var onNote: ((String) -> Void)?

    /// Keys held during the next click, drag or scroll (⌘-click, ⇧-click).
    var clickModifiers: CGEventFlags = []

    private let source: CGEventSource?
    private var heldButtons: Set<CGMouseButton> = []
    private var heldKeys: Set<CGKeyCode> = []

    init() {
        source = CGEventSource(stateID: .hidSystemState)
        // Let our own synthetic events through immediately; don't suppress the user's input.
        source?.localEventsSuppressionInterval = 0
    }

    static func isTrusted(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Pilot glides its own on-screen cursor and the user's pointer is hidden from its first step on
    /// screen in a job to the job's end. macOS has only one pointer, and menus, web pages and drags all follow it,
    /// so Pilot keeps it wherever it is working and puts it back where the user left it.
    private var virtualLocation: CGPoint?
    /// Where the user left their pointer, for as long as it's hidden.
    private(set) var pointerLeftAt: CGPoint?

    /// Where your real pointer is.
    var realLocation: CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    var currentLocation: CGPoint {
        virtualLocation ?? realLocation
    }

    /// Starts Pilot's cursor where your pointer is.
    func resetCursor() {
        virtualLocation = realLocation
        onPointerMoved?(virtualLocation ?? .zero)
    }

    // MARK: Pointer

    /// Glides the cursor to `point` with an ease-out curve. Only Pilot's cursor moves (plus drag
    /// events to the target app); the real pointer stays hidden where it is.
    func move(to point: CGPoint, dragging button: CGMouseButton? = nil) async throws {
        let start = currentLocation
        let distance = hypot(point.x - start.x, point.y - start.y)
        if pointerSpeed <= 0 || distance < 2 {
            step(to: point, dragging: button)
            return
        }
        // Long moves take a little longer but never drag on: 70–320 ms.
        let duration = min(max(distance / pointerSpeed, 0.07), 0.32)
        try await glide(from: start, to: point, duration: duration, dragging: button)
    }

    private func glide(from start: CGPoint, to point: CGPoint, duration: Double, dragging button: CGMouseButton?) async throws {
        // 60 steps a second keeps the cursor smooth without flooding apps (or the overlay).
        let steps = max(4, Int(duration * 60))
        let clock = ContinuousClock()
        let begin = clock.now
        for index in 1...steps {
            try Task.checkCancellation()
            let t = Double(index) / Double(steps)
            let eased = button == nil ? 1 - pow(1 - t, 3) : (t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2)
            let p = CGPoint(x: start.x + (point.x - start.x) * eased, y: start.y + (point.y - start.y) * eased)
            step(to: p, dragging: button)
            let due = begin + .milliseconds(Int(duration * 1000 * t))
            try await Task.sleep(until: due, clock: .continuous)
        }
        step(to: point, dragging: button)
    }

    private func step(to point: CGPoint, dragging button: CGMouseButton?) {
        virtualLocation = point
        // Only drags need real events while moving; plain moves are just Pilot's cursor.
        if button != nil { postMove(to: point, dragging: button) }
        onPointerMoved?(point)
    }

    /// Puts the cursor at `point` at once, to follow something that's moving.
    func follow(to point: CGPoint) { step(to: point, dragging: nil) }

    private func postMove(to point: CGPoint, dragging button: CGMouseButton?) {
        let type: CGEventType
        switch button {
        case .left?: type = .leftMouseDragged
        case .right?: type = .rightMouseDragged
        default: type = .mouseMoved
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button ?? .left) else { return }
        post(event)
    }

    /// Hides the user's pointer and remembers where it was. Does nothing if it's hidden already.
    func hidePointer() {
        guard pointerLeftAt == nil else { return }
        pointerLeftAt = realLocation
        PilotSystemCursor.hide()
    }

    /// Brings the (hidden) pointer to `point`, with a moment to hover, which web pages and menus need.
    private func bringPointer(to point: CGPoint) async {
        hidePointer()
        postMove(to: point, dragging: nil)
        try? await Task.sleep(for: .milliseconds(25))
    }

    /// Puts the pointer back where the user left it, still hidden, so that a click of theirs lands
    /// where they expect.
    ///
    /// It's moved with one of Pilot's own (tagged) events, not warped: after a warp macOS holds back
    /// the real mouse for a quarter of a second, and taking over felt like the mouse stalling
    /// before it moved smoothly again. Pilot's event source holds nothing back.
    func putPointerBack() {
        guard let pointerLeftAt, Self.distance(realLocation, pointerLeftAt) >= 1 else { return }
        postMove(to: pointerLeftAt, dragging: nil)
        // The move goes through the event queue: wait the few milliseconds it takes to land, so the
        // pointer is never shown for a moment where Pilot left it. (Near enough: the user's own hand
        // may already be moving it on.)
        for _ in 0..<12 where Self.distance(realLocation, pointerLeftAt) > 24 {
            usleep(1_500)
        }
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// Gives the pointer back: where the user left it, and visible.
    func returnPointer() {
        guard pointerLeftAt != nil else { return }
        putPointerBack()
        pointerLeftAt = nil
        PilotSystemCursor.showAll()
    }

    /// Hovers at `point` (menus, video controls).
    func hover(at point: CGPoint) async throws {
        try await move(to: point)
        await bringPointer(to: point)
    }

    /// The app owning the topmost window at a screen point, ignoring Skyfall's own windows.
    static func windowOwner(at point: CGPoint) -> pid_t? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let own = getpid()
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let layer = window[kCGWindowLayer as String] as? Int, layer < 1000,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0.05,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.contains(point) else { continue }
            return pid
        }
        return nil
    }

    func click(at point: CGPoint, button: PilotMouseButton = .left, count: Int = 1) async throws {
        try await move(to: point)
        try Task.checkCancellation()
        await bringPointer(to: point)
        // Stopped during the hover: don't click after all.
        try Task.checkCancellation()
        let cgButton: CGMouseButton = button == .right ? .right : .left
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        for clickNumber in 1...max(1, min(count, 3)) {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else { return }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
            heldButtons.insert(cgButton)
            post(down)
            try? await Task.sleep(for: .milliseconds(18))
            // Unless stopping already let go: a second release would drag the user's pointer here.
            if heldButtons.remove(cgButton) != nil { post(up) }
            try Task.checkCancellation()
            if clickNumber < count { try await Task.sleep(for: .milliseconds(45)) }
        }
        onClick?(point, button)
    }

    /// Clicks with keys held down, pressed and let go as real keys: some parts of macOS, such as
    /// Stage Manager, only look at the keys and not at the click.
    func click(at point: CGPoint, holding flags: CGEventFlags) async throws {
        let modifiers = Self.modifierKeys(for: flags)
        try await move(to: point)
        await bringPointer(to: point)
        for change in Self.goingDown(modifiers) {
            postModifier(change, down: true)
            try? await Task.sleep(for: .milliseconds(12))
        }
        clickModifiers = flags
        defer {
            clickModifiers = []
            for change in Self.comingUp(modifiers) { postModifier(change, down: false) }
        }
        try await click(at: point, button: .left, count: 1)
        try? await Task.sleep(for: .milliseconds(30))
    }

    func drag(from: CGPoint, to: CGPoint) async throws {
        try await drag(along: [from, to])
    }

    /// Presses at the first point, glides through the others with the button held (a freehand
    /// stroke, a curve, a lasso), and releases at the last.
    func drag(along points: [CGPoint]) async throws {
        guard let from = points.first, points.count >= 2 else { return }
        try await move(to: from)
        await bringPointer(to: from)
        try Task.checkCancellation()
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left) else { return }
        heldButtons.insert(.left)
        post(down)
        defer {
            if heldButtons.remove(.left) != nil,
               let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: currentLocation, mouseButton: .left) {
                post(up)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        if points.count == 2 {
            // A steady drag the user can follow: about half a second, a little longer for long ones.
            let to = points[1]
            let distance = hypot(to.x - from.x, to.y - from.y)
            let duration = min(max(distance / 1100, 0.4), 0.8)
            try await glide(from: from, to: to, duration: duration, dragging: .left)
        } else {
            // A path: constant speed through every point, so curves come out even. Long paths
            // speed up so a detailed stroke still takes under ~1.5 s.
            let total = zip(points, points.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
            let speed = max(1800, total / 1.5)
            for (a, b) in zip(points, points.dropFirst()) {
                try Task.checkCancellation()
                let length = hypot(b.x - a.x, b.y - a.y)
                guard length >= 0.5 else { continue }
                try await glideLinear(from: a, to: b, duration: max(0.016, length / speed))
            }
        }
        try await Task.sleep(for: .milliseconds(40))
    }

    /// Straight, even-speed movement with the left button held (one segment of a path).
    private func glideLinear(from start: CGPoint, to point: CGPoint, duration: Double) async throws {
        let steps = max(1, Int(duration * 120))
        let clock = ContinuousClock()
        let begin = clock.now
        for index in 1...steps {
            let t = Double(index) / Double(steps)
            step(to: CGPoint(x: start.x + (point.x - start.x) * t, y: start.y + (point.y - start.y) * t), dragging: .left)
            try await Task.sleep(until: begin + .milliseconds(Int(duration * 1000 * t)), clock: .continuous)
        }
    }

    /// Scrolls by `lines`; positive `dy` scrolls content down (towards the end).
    func scroll(dx: Int, dy: Int, at point: CGPoint?) async throws {
        if let point { try await move(to: point) }
        let location = currentLocation
        await bringPointer(to: location)
        // Pixel-based, in a few chunks, so it looks and feels like a trackpad scroll.
        let pixelsPerLine = 36
        let chunks = 6
        let totalY = -dy * pixelsPerLine
        let totalX = -dx * pixelsPerLine
        for i in 0..<chunks {
            try Task.checkCancellation()
            let y = Int32(totalY / chunks + (i == chunks - 1 ? totalY % chunks : 0))
            let x = Int32(totalX / chunks + (i == chunks - 1 ? totalX % chunks : 0))
            if let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) {
                event.location = location
                post(event)
            }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    // MARK: Keyboard

    /// Types text by posting Unicode keyboard events, so it works with any keyboard layout.
    /// Newlines and tabs are sent as real Return and Tab key presses.
    /// Types like a person: one real key press per character (with Shift where needed), so web
    /// apps such as Google Sheets that react to individual keys see every one. Characters the
    /// keyboard layout can't produce (emoji, accents) are sent as a single Unicode character.
    func type(_ text: String) async throws { try await type(text, quickly: false) }

    /// `quickly` leaves out the tiny pauses, for a field that surely keeps up.
    func type(_ text: String, quickly: Bool) async throws {
        let map = PilotKeyCombo.typingMap()
        for character in text {
            try Task.checkCancellation()
            switch character {
            case "\n", "\r", "\r\n":
                try await pressKey(CGKeyCode(kVK_Return), flags: [])
                try await Task.sleep(for: .milliseconds(25))
                continue
            case "\t":
                try await pressKey(CGKeyCode(kVK_Tab), flags: [])
                try await Task.sleep(for: .milliseconds(25))
                continue
            default:
                break
            }
            let units = Array(String(character).utf16)
            let stroke = map[character]
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke?.keyCode ?? 0), keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke?.keyCode ?? 0), keyDown: false) else { continue }
            // The real key code plus the exact character: apps that read either get it right.
            units.withUnsafeBufferPointer { buffer in
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
            let flags: CGEventFlags = stroke?.flags ?? []
            down.flags = flags
            up.flags = flags
            post(down)
            if !quickly { try await Task.sleep(for: .milliseconds(3)) }
            post(up)
            if !quickly { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// Pastes `text` with ⌘V, then puts back whatever was on the clipboard before.
    func paste(_ text: String) async throws {
        let pasteboard = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
            var copy: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { copy[type] = data }
            }
            return copy
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Spreadsheets read tab-separated text as cells.
        if text.contains("\t") {
            pasteboard.setString(text, forType: NSPasteboard.PasteboardType("public.utf8-tab-separated-values-text"))
        }
        defer {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                pasteboard.clearContents()
                let items = saved.map { entries -> NSPasteboardItem in
                    let item = NSPasteboardItem()
                    for (type, data) in entries { item.setData(data, forType: type) }
                    return item
                }
                if !items.isEmpty { pasteboard.writeObjects(items) }
            }
        }
        try await pressKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        try await Task.sleep(for: .milliseconds(120))
    }

    /// Presses a combination like `cmd+shift+t`, `return`, or `ctrl+left`.
    func press(_ combo: String) async throws {
        // Allow a short sequence: "cmd+a delete" or "tab tab return".
        let parts = combo.split(whereSeparator: { $0 == " " }).map(String.init).filter { !$0.isEmpty }
        for part in parts {
            guard let parsed = PilotKeyCombo.parse(part) else { throw PilotInputError.unknownKey(part) }
            let keys = parsed.isHomeOrEnd ? parsed.inMacText(focusIsText: PilotAccessibility.focusIsText()) : parsed
            if keys != parsed { onNote?("\(part) pressed the Mac's way, so it stays within the text.") }
            try await pressKey(keys.keyCode, flags: keys.flags)
            if parts.count > 1 { try await Task.sleep(for: .milliseconds(30)) }
        }
    }

    /// Presses a key like a person: modifier keys go down first and come up last, as real key
    /// events. System shortcuts (⌘Space for Spotlight, ⌘Tab) only react to real modifier presses,
    /// not to a flag on the key alone, and releasing them leaves no ⌘ stuck for later clicks.
    func pressKey(_ keyCode: CGKeyCode, flags: CGEventFlags) async throws {
        try Task.checkCancellation()
        let modifiers = Self.modifierKeys(for: flags)
        for change in Self.goingDown(modifiers) {
            postModifier(change, down: true)
            try? await Task.sleep(for: .milliseconds(8))
        }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        heldKeys.insert(keyCode)
        post(down)
        try? await Task.sleep(for: .milliseconds(14))
        post(up)
        heldKeys.remove(keyCode)
        if !modifiers.isEmpty { try? await Task.sleep(for: .milliseconds(8)) }
        for change in Self.comingUp(modifiers) { postModifier(change, down: false) }
    }

    private func postModifier(_ change: (code: CGKeyCode, held: CGEventFlags), down: Bool) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: change.code, keyDown: down) else { return }
        event.type = .flagsChanged
        event.flags = change.held
        post(event)
    }

    /// Each modifier going down, and what is held from then on.
    static func goingDown(_ modifiers: [(CGKeyCode, CGEventFlags)]) -> [(code: CGKeyCode, held: CGEventFlags)] {
        var held: CGEventFlags = []
        return modifiers.map { code, flag in
            held.insert(flag)
            return (code, held)
        }
    }

    /// They come up together. One at a time, the last would be alone for a moment, and apps that
    /// listen for a tap on a single modifier (dictation, launchers) would take that as one.
    static func comingUp(_ modifiers: [(CGKeyCode, CGEventFlags)]) -> [(code: CGKeyCode, held: CGEventFlags)] {
        modifiers.reversed().map { ($0.0, []) }
    }

    /// The physical modifier keys for a set of flags, in the order a person presses them.
    static func modifierKeys(for flags: CGEventFlags) -> [(CGKeyCode, CGEventFlags)] {
        var keys: [(CGKeyCode, CGEventFlags)] = []
        if flags.contains(.maskControl) { keys.append((CGKeyCode(kVK_Control), .maskControl)) }
        if flags.contains(.maskAlternate) { keys.append((CGKeyCode(kVK_Option), .maskAlternate)) }
        if flags.contains(.maskShift) { keys.append((CGKeyCode(kVK_Shift), .maskShift)) }
        if flags.contains(.maskCommand) { keys.append((CGKeyCode(kVK_Command), .maskCommand)) }
        return keys
    }

    /// Releases anything still held down, e.g. after an interrupted drag.
    func releaseAll() {
        let location = currentLocation
        for button in heldButtons {
            let type: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
            if let up = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button) {
                post(up)
            }
        }
        heldButtons.removeAll()
        for key in heldKeys {
            if let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) { post(up) }
        }
        heldKeys.removeAll()
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        // Mouse and scroll events take their modifier flags from the event source's state, which
        // can still say ⌘ after a shortcut like ⌘L: a click would then be a ⌘-click and open
        // links in background tabs. Only modifiers asked for by name are sent.
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
             .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            event.flags = clickModifiers
        default:
            break
        }
        event.post(tap: .cghidEventTap)
    }
}

enum PilotInputError: LocalizedError, Equatable {
    case unknownKey(String)
    case notTrusted

    var errorDescription: String? {
        switch self {
        case .unknownKey(let key): "Unknown key “\(key)”."
        case .notTrusted: "Skyfall needs Accessibility permission to control the mouse and keyboard."
        }
    }
}

// MARK: - Key combos

struct PilotKeyCombo: Equatable {
    var keyCode: CGKeyCode
    var flags: CGEventFlags

    static func == (lhs: PilotKeyCombo, rhs: PilotKeyCombo) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.flags.rawValue == rhs.flags.rawValue
    }

    var isHomeOrEnd: Bool { Int(keyCode) == kVK_Home || Int(keyCode) == kVK_End }

    /// Home and End as whoever asked for them means them: the ends of the line, or with ⌘ or ⌃ of
    /// the whole text. On a Mac they only scroll and leave the caret where it was, and with ⇧ they
    /// select everything up to the start or end of the document. Outside text they stay as they
    /// are: there they go to the top or bottom of a page, and ⌘← would leave it.
    ///
    /// Where it isn't known what has the keyboard, the whole text is still meant as such: ⌘↑ also goes to
    /// the top of a page, so nothing is lost if it isn't text. Left as it was, ⌘Home did nothing there, and
    /// a message was typed into the middle of a signature (18 December 2026).
    func inMacText(focusIsText: Bool?) -> PilotKeyCombo {
        guard isHomeOrEnd else { return self }
        let home = Int(keyCode) == kVK_Home
        let whole = flags.contains(.maskCommand) || flags.contains(.maskControl)
        let selecting = flags.contains(.maskShift)
        // Selecting a line only makes sense in text, so ⇧ says enough when the focus can't be read.
        guard focusIsText ?? whole || (selecting && !whole) else { return self }
        let key = whole ? (home ? kVK_UpArrow : kVK_DownArrow) : (home ? kVK_LeftArrow : kVK_RightArrow)
        return PilotKeyCombo(keyCode: CGKeyCode(key), flags: selecting ? [.maskCommand, .maskShift] : .maskCommand)
    }

    static let modifierNames: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "⌘": .maskCommand, "meta": .maskCommand, "super": .maskCommand, "win": .maskCommand,
        "shift": .maskShift, "⇧": .maskShift,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate, "⌥": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "ctl": .maskControl, "⌃": .maskControl,
        "fn": .maskSecondaryFn
    ]

    static let namedKeys: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "ret": kVK_Return, "⏎": kVK_Return,
        "tab": kVK_Tab, "space": kVK_Space, "spacebar": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "back": kVK_Delete, "⌫": kVK_Delete,
        "forwarddelete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
        "escape": kVK_Escape, "esc": kVK_Escape,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "arrowleft": kVK_LeftArrow, "arrowright": kVK_RightArrow, "arrowup": kVK_UpArrow, "arrowdown": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "pgup": kVK_PageUp, "pgdn": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "equals": kVK_ANSI_Equal, "plus": kVK_ANSI_Equal,
        "comma": kVK_ANSI_Comma, "period": kVK_ANSI_Period, "dot": kVK_ANSI_Period, "slash": kVK_ANSI_Slash,
        "semicolon": kVK_ANSI_Semicolon, "quote": kVK_ANSI_Quote, "backslash": kVK_ANSI_Backslash,
        "leftbracket": kVK_ANSI_LeftBracket, "rightbracket": kVK_ANSI_RightBracket, "grave": kVK_ANSI_Grave, "backtick": kVK_ANSI_Grave
    ]

    /// ANSI positions, used when the current layout can't be read.
    static let ansiCharacters: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave
    ]

    /// Parses `cmd+shift+t`, `Command-T`, `ctrl+left`, `return`, `⌘C`.
    static func parse(_ raw: String, layout: [Character: Int]? = nil) -> PilotKeyCombo? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        // Glyph shorthand like ⌘⇧T.
        var flags: CGEventFlags = []
        let glyphs: [Character: CGEventFlags] = ["⌘": .maskCommand, "⇧": .maskShift, "⌥": .maskAlternate, "⌃": .maskControl]
        while let first = text.first, let flag = glyphs[first], text.count > 1 {
            flags.insert(flag)
            text.removeFirst()
            if text.first == "+" || text.first == "-" { text.removeFirst() }
        }
        let separators = CharacterSet(charactersIn: "+")
        var parts = text.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
        // "Command-T" style.
        if parts.count == 1, text.contains("-"), text.count > 2 {
            parts = text.components(separatedBy: "-")
        }
        // "cmd++" means command and plus.
        if text.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["plus"] }
        parts = parts.filter { !$0.isEmpty }
        guard let keyName = parts.last else { return nil }
        for modifier in parts.dropLast() {
            guard let flag = modifierNames[modifier.lowercased()] else { return nil }
            flags.insert(flag)
        }
        let lower = keyName.lowercased()
        if let named = namedKeys[lower] {
            return PilotKeyCombo(keyCode: CGKeyCode(named), flags: flags)
        }
        if let modifierOnly = modifierNames[lower], parts.count == 1 {
            _ = modifierOnly
            return nil
        }
        guard lower.count == 1, let character = lower.first else { return nil }
        let map = layout ?? currentLayoutMap()
        if let code = map[character] ?? ansiCharacters[character] {
            // A capital letter means shift, as people write "cmd+T".
            if keyName.first?.isUppercase == true, keyName.first?.isLetter == true { flags.insert(.maskShift) }
            return PilotKeyCombo(keyCode: CGKeyCode(code), flags: flags)
        }
        return nil
    }

    nonisolated(unsafe) private static var cachedLayout: (id: String, map: [Character: Int])?
    nonisolated(unsafe) private static var cachedTyping: (id: String, map: [Character: (keyCode: Int, flags: CGEventFlags)])?

    /// Every character the active keyboard layout can type, with its key and whether it needs
    /// Shift or Option — e.g. "A" → (A key, Shift), "@" → (2 key, Shift) on a US layout.
    static func typingMap() -> [Character: (keyCode: Int, flags: CGEventFlags)] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
              let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [" ": (kVK_Space, [])] }
        let sourceID = Unmanaged<CFString>.fromOpaque(idPointer).takeUnretainedValue() as String
        if let cached = cachedTyping, cached.id == sourceID { return cached.map }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        var map: [Character: (keyCode: Int, flags: CGEventFlags)] = [" ": (kVK_Space, [])]
        let modifierSets: [(UInt32, CGEventFlags)] = [
            (0, []),
            (UInt32((shiftKey >> 8) & 0xFF), .maskShift),
            (UInt32((optionKey >> 8) & 0xFF), .maskAlternate),
            (UInt32(((shiftKey | optionKey) >> 8) & 0xFF), [.maskShift, .maskAlternate])
        ]
        layoutData.withUnsafeBytes { raw in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for (modifierState, flags) in modifierSets {
                for code in 0..<128 {
                    // Skip keys that aren't characters (arrows, function keys, Return…).
                    if [kVK_Return, kVK_Tab, kVK_Space, kVK_Delete, kVK_Escape, kVK_ForwardDelete, kVK_ANSI_KeypadEnter].contains(code) { continue }
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var length = 0
                    let status = UCKeyTranslate(
                        layout, UInt16(code), UInt16(kUCKeyActionDown), modifierState, UInt32(LMGetKbdType()),
                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, chars.count, &length, &chars
                    )
                    guard status == noErr, length == 1, deadKeyState == 0,
                          let scalar = UnicodeScalar(chars[0]), scalar.value >= 0x20, scalar.value != 0x7F else { continue }
                    let character = Character(scalar)
                    // Prefer the simplest way to type each character; keypad keys come last.
                    if map[character] == nil { map[character] = (code, flags) }
                }
            }
        }
        cachedTyping = (sourceID, map)
        return map
    }

    /// Maps characters to key codes for the active keyboard layout, so `cmd+z` hits the right key on AZERTY.
    static func currentLayoutMap() -> [Character: Int] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return ansiCharacters }
        let sourceID = Unmanaged<CFString>.fromOpaque(idPointer).takeUnretainedValue() as String
        if let cached = cachedLayout, cached.id == sourceID { return cached.map }
        guard let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return ansiCharacters }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        var map: [Character: Int] = [:]
        layoutData.withUnsafeBytes { raw in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for code in 0..<128 {
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(
                    layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, chars.count, &length, &chars
                )
                guard status == noErr, length == 1,
                      let scalar = UnicodeScalar(chars[0]) else { continue }
                let character = Character(scalar).lowercased().first ?? Character(scalar)
                if map[character] == nil, !character.isWhitespace, scalar.value >= 0x21 {
                    map[character] = code
                }
            }
        }
        if map.count < 20 { map = ansiCharacters }
        cachedLayout = (sourceID, map)
        return map
    }
}


// MARK: - Hiding the system pointer

/// Hides the user's real pointer while Pilot works, so they only ever see Pilot's cursor.
/// macOS only lets the frontmost app hide the pointer, unless the window server is told this app
/// may do it from the background. That switch isn't public API, so it's looked up at run time and
/// skipped (the pointer just stays visible for that instant) if it's not there.
///
/// Other apps can bring the pointer back while it's hidden: it showed on top of Pilot's own cursor
/// when Pilot paused between steps (19 December 2026). So while it's meant to be hidden, it's
/// looked at ten times a second, and whenever another app comes to the front, and hidden again.
enum PilotSystemCursor {
    private typealias ConnectionFunction = @convention(c) () -> Int32
    private typealias SetPropertyFunction = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private typealias VisibleFunction = @convention(c) () -> Int32
    nonisolated(unsafe) private static var prepared = false
    nonisolated(unsafe) private static var hiddenCount = 0
    nonisolated(unsafe) private static var keeper: Timer?
    nonisolated(unsafe) private static var appObserver: NSObjectProtocol?
    /// How often it has been hidden again since it was first hidden. Something that shows it over
    /// and over isn't fought for ever.
    nonisolated(unsafe) private static var hiddenAgain = 0
    /// `CGCursorIsVisible`, deprecated but still answering. Looked up at run time.
    nonisolated(unsafe) private static var isVisible: VisibleFunction?
    /// Told when the pointer had come back by itself and was hidden again, with the app in front.
    nonisolated(unsafe) static var onShownBySomethingElse: (@MainActor (String) -> Void)?

    private static func allowBackgroundHiding() {
        guard !prepared else { return }
        prepared = true
        guard let handle = dlopen(nil, RTLD_NOW) else { return }
        isVisible = dlsym(handle, "CGCursorIsVisible").map { unsafeBitCast($0, to: VisibleFunction.self) }
        guard let connectionSymbol = dlsym(handle, "_CGSDefaultConnection"),
              let setSymbol = dlsym(handle, "CGSSetConnectionProperty") else { return }
        let connection = unsafeBitCast(connectionSymbol, to: ConnectionFunction.self)()
        let setProperty = unsafeBitCast(setSymbol, to: SetPropertyFunction.self)
        _ = setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    @MainActor
    static func hide() {
        allowBackgroundHiding()
        hiddenCount += 1
        CGDisplayHideCursor(CGMainDisplayID())
        if hiddenCount == 1 { startKeeping() }
    }

    @MainActor
    static func show() {
        guard hiddenCount > 0 else { return }
        hiddenCount -= 1
        CGDisplayShowCursor(CGMainDisplayID())
        if hiddenCount == 0 { stopKeeping() }
    }

    /// Makes sure the pointer is visible (e.g. when Pilot stops mid-action).
    @MainActor
    static func showAll() {
        while hiddenCount > 0 { show() }
    }

    // MARK: Keeping it hidden

    @MainActor
    private static func startKeeping() {
        guard keeper == nil else { return }
        hiddenAgain = 0
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { hideAgainIfShown() }
        }
        // Common modes: also while a menu is open or something is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        keeper = timer
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { hideAgainIfShown() }
        }
    }

    @MainActor
    private static func stopKeeping() {
        keeper?.invalidate()
        keeper = nil
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = nil
    }

    /// Hides the pointer again if something showed it. Never shows it, not even for an instant:
    /// each hide here is counted, and `showAll` undoes them all.
    @MainActor
    static func hideAgainIfShown() {
        guard hiddenCount > 0 else { return }
        let display = CGMainDisplayID()
        guard let isVisible else {
            // Nothing to ask: hide once more and take it back, which leaves the count as it was.
            CGDisplayHideCursor(display)
            CGDisplayShowCursor(display)
            return
        }
        guard isVisible() != 0, hiddenAgain < 20 else { return }
        hiddenAgain += 1
        hiddenCount += 1
        CGDisplayHideCursor(display)
        // Hiding again wasn't enough: the window server only hides on the way from none to one.
        // It's on screen already, so showing first changes nothing the user can see.
        if isVisible() != 0 {
            CGDisplayShowCursor(display)
            CGDisplayHideCursor(display)
        }
        onShownBySomethingElse?(NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app")
    }
}
