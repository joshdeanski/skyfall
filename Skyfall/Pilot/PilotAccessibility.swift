import AppKit
import ApplicationServices
import Foundation
@preconcurrency import Vision

/// Something on screen the model can refer to as `@id`.
struct PilotElement: Equatable, Sendable {
    var id: Int
    var role: String
    var label: String
    /// Global CoreGraphics points (top-left origin).
    var frame: CGRect
    var source: Source
    var isEnabled: Bool = true
    /// On/off for checkboxes, switches and toggle buttons, when the app reports it.
    var isOn: Bool? = nil
    /// The active tool, tab or item (toolbar buttons, segmented controls, tabs, rows).
    var isSelected: Bool = false

    enum Source: String, Sendable {
        case accessibility
        case text
        case menu
    }

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    /// Short role name for the prompt.
    var shortRole: String {
        switch role {
        case "AXButton", "AXPopUpButton", "AXMenuButton": "button"
        case "AXTextField", "AXSearchField", "AXComboBox": "field"
        case "AXTextArea": "textarea"
        case "AXLink": "link"
        case "AXCheckBox": "checkbox"
        case "AXRadioButton": "radio"
        case "AXTab", "AXTabButton": "tab"
        case "AXMenuItem", "AXMenuBarItem": "menu"
        case "AXRow", "AXCell", "AXOutlineRow": "row"
        case "AXImage": "image"
        case "AXSlider": "slider"
        case "AXStaticText": "text"
        case "AXDisclosureTriangle": "disclosure"
        case "AXDockItem", "AXApplicationDockItem": "dock"
        case "OCR": "text"
        default: role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role
        }
    }
}

/// A snapshot of what's on screen, numbered for the model.
struct PilotScene: Sendable {
    var appName: String
    var bundleID: String?
    var windowTitle: String?
    var elements: [PilotElement]
    var focusedLabel: String?
    /// The text in the focused field (clipped), so the model can check what it typed.
    var focusedValue: String?
    var selectedText: String?
    var windowFrame: CGRect?

    /// Whether the app described only part of its window (a browser listing its sidebar but none
    /// of the page): the rest has to be read from the screen.
    var leavesWindowUndescribed: Bool {
        guard let window = windowFrame, window.width > 300, window.height > 200 else { return false }
        let columns = 4, rows = 3
        let frames = elements.filter { $0.source == .accessibility && $0.shortRole != "dock" }.map(\.frame)
        var covered = 0
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = CGRect(x: window.minX + window.width * CGFloat(column) / CGFloat(columns),
                                  y: window.minY + window.height * CGFloat(row) / CGFloat(rows),
                                  width: window.width / CGFloat(columns), height: window.height / CGFloat(rows))
                if frames.contains(where: { $0.intersects(cell) }) { covered += 1 }
            }
        }
        return covered * 2 < columns * rows
    }

    /// The longest list the model gets. A design app with something selected has about 100
    /// controls, and the ones that matter (fill, stroke) come last.
    var promptLimit: Int { 90 }

    /// Collapses whitespace and newlines so a label can't break the one-element-per-line list.
    static func oneLine(_ text: String, limit: Int) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let clipped = collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
        return clipped.replacingOccurrences(of: "\"", with: "'")
    }

    func element(_ id: Int) -> PilotElement? {
        elements.first { $0.id == id }
    }

    /// What can be used comes first: named controls that are enabled, then rows, then text, then
    /// controls that are greyed out or have no name. Capped on busy screens, so the model reads
    /// less and answers faster.
    func prioritized(limit: Int) -> [PilotElement] {
        func isDock(_ element: PilotElement) -> Bool { element.shortRole == "dock" }
        func rank(_ element: PilotElement) -> Int {
            switch element.role {
            case "AXStaticText", "OCR", "AXImage": return element.label.isEmpty ? 4 : 2
            case "AXRow", "AXCell", "AXOutlineRow": return 1
            default:
                if !element.isEnabled { return 3 }
                // A nameless field can still be typed in, and a nameless colour well matters.
                let usable = ["field", "textarea", "slider", "checkbox", "colorwell"].contains(element.shortRole)
                return element.label.isEmpty && !usable ? 3 : 0
            }
        }
        guard elements.count > limit else { return elements }
        // Keep a few Dock items for switching apps even on busy screens.
        let dock = elements.filter(isDock).prefix(min(8, limit))
        let sorted = elements.enumerated().filter { !isDock($0.element) }.sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        return (sorted.prefix(limit - dock.count) + dock).sorted { $0.id < $1.id }
    }

    /// The element list as compact prompt lines: `@12 button "Send" (840,610)`.
    func promptLines(frame: PilotEncodedFrame?, limit: Int? = nil) -> String {
        var lines: [String] = []
        for element in prioritized(limit: limit ?? promptLimit) {
            var line = "@\(element.id) \(element.shortRole)"
            let label = Self.oneLine(element.label, limit: 90)
            if !label.isEmpty {
                line += " \"\(label)\""
            }
            if let frame {
                let p = frame.imagePoint(fromScreenPoint: element.center)
                line += " (\(Int(p.x)),\(Int(p.y)))"
            }
            if element.isSelected { line += " [selected]" }
            if let on = element.isOn, !element.isSelected { line += on ? " [on]" : " [off]" }
            if !element.isEnabled { line += " disabled" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

/// Reads the frontmost app's interface through the Accessibility API, with on-device text
/// recognition as a fallback for apps that expose little (canvases, games, some Electron apps).
enum PilotAccessibility {
    static let interestingRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXSearchField", "AXComboBox",
        "AXTextArea", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXTabButton", "AXMenuItem",
        "AXRow", "AXCell", "AXOutlineRow", "AXSlider", "AXDisclosureTriangle", "AXIncrementor",
        "AXColorWell", "AXSegmentedControl", "AXDockItem", "AXApplicationDockItem", "AXImage", "AXStaticText",
        "AXHeading", "AXSwitch", "AXToggle"
    ]

    /// Containers whose children don't matter when the container itself is off screen.
    static let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXWebArea", "AXList", "AXTable", "AXOutline", "AXSplitGroup", "AXLayoutArea", "AXSection", "AXGenericElement"
    ]

    private static let accessibilityLock = NSLock()
    nonisolated(unsafe) private static var wokenPIDs: Set<pid_t> = []
    nonisolated(unsafe) private static var enhancedPIDs: Set<pid_t> = []

    /// Chromium browsers and Electron apps only build their accessibility tree once an assistive
    /// app asks for it. Without this, a browser page shows Pilot nothing but OCR'd text.
    /// macOS answers accessibility questions about Skyfall's own windows on the thread that asks,
    /// and SwiftUI then works out those windows' views right there. Off the main thread that stops
    /// the app, so Skyfall's own windows are only ever read on the main thread.
    nonisolated static func mayRead(_ element: AXUIElement) -> Bool {
        if Thread.isMainThread { return true }
        var pid: pid_t = 0
        // The whole-system element asks whichever app is in front.
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else { return !ownAppInFront }
        return pid != getpid()
    }

    nonisolated static var ownAppInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
    }

    static func wakeAccessibility(_ app: AXUIElement, pid: pid_t, enhanced: Bool) {
        guard mayRead(app) else { return }
        let (needsManual, needsEnhanced) = accessibilityLock.withLock { () -> (Bool, Bool) in
            let manual = wokenPIDs.insert(pid).inserted
            let enhance = enhanced && enhancedPIDs.insert(pid).inserted
            return (manual, enhance)
        }
        if needsManual {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        if needsEnhanced {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    /// Turns the "enhanced" switch back off when Pilot closes (it can slow some apps' animations).
    static func restoreAccessibility() {
        let pids = accessibilityLock.withLock { () -> Set<pid_t> in
            let all = enhancedPIDs
            enhancedPIDs.removeAll()
            wokenPIDs.removeAll()
            return all
        }
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            guard mayRead(app) else { continue }
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    /// Scans the frontmost app's focused window (and the Dock). Runs off the main thread.
    static func scan(displayBounds: CGRect, budget: TimeInterval = 0.3, excludingPID: pid_t? = getpid()) async -> PilotScene {
        await Task.detached(priority: .userInitiated) {
            scanSync(displayBounds: displayBounds, budget: budget, excludingPID: excludingPID)
        }.value
    }

    static func scanSync(displayBounds: CGRect, budget: TimeInterval, excludingPID: pid_t?) -> PilotScene {
        let started = Date()
        guard let app = PilotWindows.frontApp else {
            return PilotScene(appName: "Unknown", bundleID: nil, windowTitle: nil, elements: [])
        }
        var raw: [PilotElement] = []
        var windowTitle: String?
        var focusedLabel: String?
        var focusedValue: String?
        var selectedText: String?
        var windowFrame: CGRect?
        if app.processIdentifier != excludingPID {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, 0.12)
            wakeAccessibility(appElement, pid: app.processIdentifier, enhanced: false)
            if let window = copy(appElement, kAXFocusedWindowAttribute) as! AXUIElement? ?? firstWindow(appElement) {
                windowTitle = copy(window, kAXTitleAttribute) as? String
                windowFrame = frame(of: window)
                walk(window, into: &raw, displayBounds: displayBounds, started: started, budget: budget)
                // Still almost nothing? Many Chromium browsers also need the "enhanced" switch;
                // the tree fills in by the next look.
                let interactive = raw.filter { $0.role != "AXStaticText" && $0.role != "AXImage" }.count
                if interactive < 6 {
                    wakeAccessibility(appElement, pid: app.processIdentifier, enhanced: true)
                }
            }
            if let focused = copy(appElement, kAXFocusedUIElementAttribute) as! AXUIElement? {
                focusedLabel = label(of: focused)
                if let value = copy(focused, kAXValueAttribute) as? String {
                    focusedValue = value.count > 800 ? String(value.prefix(400)) + " … " + String(value.suffix(400)) : value
                }
                if let selected = copy(focused, kAXSelectedTextAttribute) as? String, !selected.isEmpty {
                    selectedText = String(selected.prefix(200))
                }
            }
        }
        // The Dock is always handy for switching apps.
        if Date().timeIntervalSince(started) < budget,
           let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(dockElement, 0.08)
            var dockItems: [PilotElement] = []
            walk(dockElement, into: &dockItems, displayBounds: displayBounds, started: started, budget: budget + 0.05, maxDepth: 4)
            raw.append(contentsOf: dockItems.filter { $0.role == "AXApplicationDockItem" || $0.role == "AXDockItem" }.prefix(30))
        }
        let elements = dedupe(raw).enumerated().map { index, element -> PilotElement in
            var element = element
            element.id = index + 1
            return element
        }
        return PilotScene(appName: app.localizedName ?? "App", bundleID: app.bundleIdentifier, windowTitle: windowTitle, elements: elements, focusedLabel: focusedLabel, focusedValue: focusedValue, selectedText: selectedText, windowFrame: windowFrame)
    }

    private static func firstWindow(_ app: AXUIElement) -> AXUIElement? {
        (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first
    }

    private static func walk(
        _ root: AXUIElement,
        into result: inout [PilotElement],
        displayBounds: CGRect,
        started: Date,
        budget: TimeInterval,
        maxDepth: Int = 28
    ) {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count {
            if Date().timeIntervalSince(started) > budget || visited > 8000 || result.count > 500 { break }
            let (element, depth) = queue[head]
            head += 1
            visited += 1
            let role = copy(element, kAXRoleAttribute) as? String ?? ""
            let elementFrame = frame(of: element)
            // Skip whole off-screen sections (long web pages, hidden panels).
            if containerRoles.contains(role), let elementFrame, !elementFrame.isEmpty, !elementFrame.intersects(displayBounds) {
                continue
            }
            if interestingRoles.contains(role), let frame = elementFrame,
               frame.width >= 3, frame.height >= 3, frame.intersects(displayBounds) {
                let text = withValue(label(of: element), role: role, element: element)
                // Bare static text and images only help when they say something.
                let keep: Bool
                switch role {
                case "AXStaticText": keep = !text.isEmpty && text.count <= 160
                case "AXImage": keep = !text.isEmpty
                case "AXRow", "AXCell", "AXOutlineRow", "AXHeading": keep = !text.isEmpty
                default: keep = true
                }
                if keep {
                    let enabled = (copy(element, kAXEnabledAttribute) as? Bool) ?? true
                    var state: Bool?
                    if ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle"].contains(role) || (role == "AXButton" && (copy(element, kAXSubroleAttribute) as? String) == "AXToggle"),
                       let number = copy(element, kAXValueAttribute) as? NSNumber {
                        state = number.boolValue
                    }
                    var item = PilotElement(id: 0, role: role, label: text, frame: frame, source: .accessibility, isEnabled: enabled, isOn: state)
                    if role != "AXStaticText" {
                        if (copy(element, kAXSelectedAttribute) as? Bool) == true {
                            item.isSelected = true
                        } else if ["AXRadioButton", "AXTab", "AXTabButton"].contains(role), (copy(element, kAXValueAttribute) as? NSNumber)?.boolValue == true {
                            item.isSelected = true
                            item.isOn = nil
                        }
                    }
                    result.append(item)
                }
            }
            guard depth < maxDepth else { continue }
            // Don't descend into text-heavy containers' every character run.
            if role == "AXTextArea" || role == "AXStaticText" { continue }
            if let children = copy(element, kAXVisibleChildrenAttribute) as? [AXUIElement] ?? copy(element, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children.prefix(250) { queue.append((child, depth + 1)) }
            }
        }
    }

    /// Adds what a display or slider currently reads ("Edit field: 69,104", "Brightness: 0.82"),
    /// which its label alone leaves out.
    private static func withValue(_ label: String, role: String, element: AXUIElement) -> String {
        guard ["AXStaticText", "AXSlider", "AXIncrementor", "AXPopUpButton"].contains(role) else { return label }
        let raw = copy(element, kAXValueAttribute)
        let value: String
        if let text = raw as? String {
            value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if role != "AXStaticText", let number = raw as? NSNumber {
            value = String(format: "%g", (number.doubleValue * 100).rounded() / 100)
        } else {
            return label
        }
        guard !value.isEmpty, value.count <= 80, value != label else { return label }
        return label.isEmpty ? value : label + ": " + value
    }

    /// `withoutValue`: what's typed in a field isn't its name.
    static func label(of element: AXUIElement, withoutValue: Bool = false) -> String {
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            if let text = copy(element, attribute) as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        if !withoutValue, let value = copy(element, kAXValueAttribute) as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(80)) }
        }
        if let titleElement = copy(element, kAXTitleUIElementAttribute) as! AXUIElement?,
           let text = copy(titleElement, kAXValueAttribute) as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copy(element, kAXPositionAttribute),
              let sizeValue = copy(element, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable force_cast
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        // swiftlint:enable force_cast
        return CGRect(origin: point, size: size)
    }

    static func copy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        guard mayRead(element) else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    /// Drops near-duplicates (a button and its own label text) and tiny overlaps, keeping the most useful.
    static func dedupe(_ elements: [PilotElement]) -> [PilotElement] {
        var kept: [PilotElement] = []
        for element in elements {
            if let index = kept.firstIndex(where: { other in
                let a = other.frame, b = element.frame
                let overlap = a.intersection(b)
                guard !overlap.isNull else { return false }
                let ratio = (overlap.width * overlap.height) / max(1, min(a.width * a.height, b.width * b.height))
                return ratio > 0.85 && (other.label == element.label || element.label.isEmpty || other.label.isEmpty)
            }) {
                // Prefer the interactive one, then the one with a label.
                let existing = kept[index]
                if existing.role == "AXStaticText", element.role != "AXStaticText" {
                    var replacement = element
                    if replacement.label.isEmpty { replacement.label = existing.label }
                    kept[index] = replacement
                } else if existing.label.isEmpty, !element.label.isEmpty {
                    kept[index].label = element.label
                }
                continue
            }
            kept.append(element)
        }
        return kept
    }

    /// The front app's window title, read quickly (nil if it has none or doesn't answer).
    static func frontWindowTitle() -> String? {
        guard let app = PilotWindows.frontApp else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.08)
        let window = (copy(element, kAXFocusedWindowAttribute) as! AXUIElement?) ?? firstWindow(element)
        return window.flatMap { copy($0, kAXTitleAttribute) as? String }
    }

    /// A browser tab that hasn't got its page yet: no title, "Untitled", "New Tab", or still the
    /// address it was sent to.
    static func titleLooksLoading(_ title: String?) -> Bool {
        let text = (title ?? "").trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        if lower.isEmpty || ["untitled", "new tab", "loading…", "loading..."].contains(lower) { return true }
        return !lower.contains(" ") && lower.contains(".") && !lower.hasSuffix(".")
    }

    /// Something that identifies the focused element (role + frame), to notice focus moving.
    static func focusedElementSignature() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.06)
        guard let focused = copy(systemWide, kAXFocusedUIElementAttribute) as! AXUIElement? else { return nil }
        let role = copy(focused, kAXRoleAttribute) as? String ?? "?"
        let rect = frame(of: focused).map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))" } ?? "-"
        return role + "@" + rect
    }

    /// Whether the keyboard focus is in text, as far as the app in front tells.
    /// Whether the space bar or Return would press something: a button, link or switch has the keyboard.
    static func focusIsButton() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        guard let focused = copy(systemWide, kAXFocusedUIElementAttribute) as! AXUIElement?, let role = copy(focused, kAXRoleAttribute) as? String else { return false }
        return [kAXButtonRole, "AXLink", kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, "AXSwitch"].contains(role)
    }

    /// nil when the app in front doesn't tell what has the keyboard, as some browsers don't.
    /// The name of whatever has the keyboard right now (any app), such as a text box's label.
    static func focusedLabel() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        guard let focused = copy(systemWide, kAXFocusedUIElementAttribute) as! AXUIElement? else { return nil }
        let text = label(of: focused, withoutValue: true)
        return text.isEmpty ? nil : String(text.prefix(40))
    }

    static func focusIsText() -> Bool? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        guard let focused = copy(systemWide, kAXFocusedUIElementAttribute) as! AXUIElement?,
              let role = copy(focused, kAXRoleAttribute) as? String else { return nil }
        return [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role)
    }

    /// The text in whatever field has keyboard focus right now (any app), for checking typing.
    static func focusedValueNow() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        guard let focused = copy(systemWide, kAXFocusedUIElementAttribute) as! AXUIElement? else { return nil }
        return copy(focused, kAXValueAttribute) as? String
    }

    /// The edges of the control or item at a point, as its app tells them: a button, row, tab or field,
    /// not a whole panel. nil when the app doesn't say, or what's there is the size of a panel.
    nonisolated static func itemFrame(at point: CGPoint) -> CGRect? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.15)
        guard mayRead(systemWide) else { return nil }
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &found) == .success, var element = found else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != getpid() else { return nil }
        let items: Set<String> = [kAXButtonRole, kAXRowRole, kAXCellRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXMenuButtonRole, kAXPopUpButtonRole, "AXLink", kAXMenuItemRole, kAXComboBoxRole, kAXDisclosureTriangleRole]
        // Words or a picture inside a button or a row: the button or row is the thing.
        for _ in 0..<3 {
            let role = copy(element, kAXRoleAttribute) as? String ?? ""
            guard [kAXStaticTextRole, kAXImageRole, kAXGroupRole].contains(role), let parent = copy(element, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            let up = parent as! AXUIElement
            guard items.contains(copy(up, kAXRoleAttribute) as? String ?? "") else { break }
            element = up
        }
        guard let frame = frame(of: element), frame.width >= 6, frame.height >= 6, frame.width <= 700, frame.height <= 220 else { return nil }
        return frame
    }

    /// The accessibility element under a screen point, used for safety checks before clicking.
    static func elementLabel(at point: CGPoint) -> (role: String, label: String, app: String?)? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        guard mayRead(systemWide) else { return nil }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        let role = copy(element, kAXRoleAttribute) as? String ?? ""
        var text = label(of: element)
        if text.isEmpty, let parent = copy(element, kAXParentAttribute) as! AXUIElement? {
            text = label(of: parent)
        }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = NSRunningApplication(processIdentifier: pid)?.localizedName
        return (role, text, app)
    }

    // MARK: Text recognition fallback

    /// Finds visible text with Vision, for apps whose accessibility tree is thin.
    /// The first time in a process, macOS has to load what it reads with. Better before anybody waits for it.
    static func warmUpReading() {
        guard let context = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue), let image = context.makeImage() else { return }
        let frame = PilotFrame(image: image, capturedAt: Date(), sequence: 0, displayID: 0, displayBounds: CGRect(x: 0, y: 0, width: 64, height: 32))
        Task.detached(priority: .utility) { _ = await recognizeText(in: frame) }
    }

    static func recognizeText(in frame: PilotFrame, maxResults: Int = 80, fast: Bool = false) async -> [PilotElement] {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            // `.fast` garbles UI text badly; `.accurate` costs more but the labels are usable.
            request.recognitionLevel = fast ? .fast : .accurate
            request.usesLanguageCorrection = !fast
            request.minimumTextHeight = 0.008
            let handler = VNImageRequestHandler(cgImage: frame.image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return []
            }
            let observations = request.results ?? []
            let bounds = frame.displayBounds
            return observations.prefix(maxResults).compactMap { observation -> PilotElement? in
                guard let candidate = observation.topCandidates(1).first, candidate.confidence > 0.3 else { return nil }
                let box = observation.boundingBox // normalized, bottom-left origin
                let rect = CGRect(
                    x: bounds.minX + box.minX * bounds.width,
                    y: bounds.minY + (1 - box.maxY) * bounds.height,
                    width: box.width * bounds.width,
                    height: box.height * bounds.height
                )
                return PilotElement(id: 0, role: "OCR", label: candidate.string, frame: rect, source: .text)
            }
        }.value
    }

    /// Adds OCR'd text that isn't already covered by an accessibility element, renumbering everything.
    static func merge(_ scene: PilotScene, text: [PilotElement]) -> PilotScene {
        var combined = scene.elements
        for item in text {
            let covered = combined.contains { existing in
                existing.frame.insetBy(dx: -4, dy: -4).contains(CGPoint(x: item.frame.midX, y: item.frame.midY))
            }
            if !covered { combined.append(item) }
        }
        var result = scene
        result.elements = combined.enumerated().map { index, element in
            var element = element
            element.id = index + 1
            return element
        }
        return result
    }
}
