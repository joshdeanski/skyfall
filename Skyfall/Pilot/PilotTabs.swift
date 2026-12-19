import AppKit
import ApplicationServices

/// The tabs of a browser's front window, read from the browser itself and never from the page in it.
/// Works for tabs along the top and for a list of them at the side, whatever the browser.
enum PilotTabs {
    struct Tab: Sendable, Equatable {
        var title: String
        /// On the display, in points.
        var frame: CGRect
    }

    /// Call it off the main thread. Empty when the browser doesn't tell.
    static func list(in pid: pid_t) -> [Tab] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.4)
        guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute), let title = text(window, kAXTitleAttribute) else { return [] }
        var found: [Tab] = []
        func read(_ element: AXUIElement, _ depth: Int) {
            guard found.isEmpty, depth < 12 else { return }
            let role = text(element, kAXRoleAttribute) ?? ""
            // What's in the page isn't the browser's.
            if role == "AXWebArea" { return }
            let parts = children(element)
            var group: [Tab] = []
            if role == "AXTabGroup" || parts.contains(where: { text($0, kAXSubroleAttribute) == "AXTabButton" }) {
                group = parts.filter { ["AXRadioButton", "AXTab", "AXButton"].contains(text($0, kAXRoleAttribute) ?? "") }.compactMap(tab)
            } else if ["AXOutline", "AXTable", "AXList"].contains(role) {
                group = parts.filter { text($0, kAXRoleAttribute) == "AXRow" }.compactMap(tab)
            }
            // The list that has the window's own title in it is the one with the tabs.
            if group.contains(where: { isSame($0.title, title) }) { found = group; return }
            for part in parts { read(part, depth + 1) }
        }
        read(window, 0)
        return found
    }

    /// Whether a tab and a window's title are about the same page. Browsers shorten long titles in the
    /// middle or at the end, and add a sign when there's sound.
    static func isSame(_ a: String, _ b: String) -> Bool {
        func plain(_ title: String) -> String { String(title.lowercased().prefix { $0 != "…" }.filter { $0.isLetter || $0.isNumber }) }
        let a = plain(a), b = plain(b)
        guard !a.isEmpty, !b.isEmpty else { return a == b }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    /// Whether a page with this title is on the site of `host`. Titles end or begin with the site's
    /// name: "How to build a shed - YouTube" is on youtube.com.
    static func isOn(_ host: String, _ title: String) -> Bool {
        var parts = host.lowercased().split(separator: ".").map(String.init)
        if let first = parts.first, ["www", "m"].contains(first) { parts.removeFirst() }
        // "com.au" and the like count as one ending. With anything more in front, the name isn't known.
        if parts.count == 3, parts[1].count <= 3, parts[2].count == 2 { parts.removeLast() }
        guard parts.count == 2, let name = parts.first, name.count > 2 else { return false }
        let pieces = title.lowercased().components(separatedBy: CharacterSet(charactersIn: "|·•,:–—")).flatMap { $0.components(separatedBy: " - ") }
        return pieces.contains { $0.filter { $0.isLetter || $0.isNumber } == name.filter { $0.isLetter || $0.isNumber } }
    }

    // MARK: Asking

    private static func tab(_ element: AXUIElement) -> Tab? {
        guard let title = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap({ text(element, $0) }).first(where: { !$0.isEmpty }) ?? words(in: element, 0), let frame = frame(element) else { return nil }
        return Tab(title: title.trimmingCharacters(in: .whitespaces), frame: frame)
    }

    private static func words(in element: AXUIElement, _ depth: Int) -> String? {
        if text(element, kAXRoleAttribute) == kAXStaticTextRole, let value = text(element, kAXValueAttribute), !value.isEmpty { return value }
        guard depth < 5 else { return nil }
        for part in children(element) { if let found = words(in: part, depth + 1) { return found } }
        return nil
    }

    private static func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard PilotAccessibility.mayRead(element) else { return nil }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func text(_ element: AXUIElement, _ name: String) -> String? { copy(element, name) as? String }
    private static func children(_ element: AXUIElement) -> [AXUIElement] { copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = copy(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let place = copy(element, kAXPositionAttribute), let extent = copy(element, kAXSizeAttribute), CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size), size.width > 2, size.height > 2 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

/// Where someone can ask for the window in front to go, without saying it in numbers.
enum PilotWindowMove: String, CaseIterable, Sendable {
    case leftHalf = "left_half", rightHalf = "right_half", topHalf = "top_half", bottomHalf = "bottom_half", fill, centre
    case wider, narrower, taller, shorter, bigger, smaller

    /// `window` and `usable`, the part of the display that windows can fill, in points.
    func frame(of window: CGRect, in usable: CGRect, little: Bool) -> CGRect {
        let step = little ? 0.15 : 0.25
        var frame = window
        switch self {
        case .leftHalf: return CGRect(x: usable.minX, y: usable.minY, width: usable.width / 2, height: usable.height)
        case .rightHalf: return CGRect(x: usable.midX, y: usable.minY, width: usable.width / 2, height: usable.height)
        case .topHalf: return CGRect(x: usable.minX, y: usable.minY, width: usable.width, height: usable.height / 2)
        case .bottomHalf: return CGRect(x: usable.minX, y: usable.midY, width: usable.width, height: usable.height / 2)
        case .fill: return usable
        case .centre: frame.origin = CGPoint(x: usable.midX - window.width / 2, y: usable.midY - window.height / 2)
        case .wider: frame.size.width *= 1 + step
        case .narrower: frame.size.width *= 1 - step
        case .taller: frame.size.height *= 1 + step
        case .shorter: frame.size.height *= 1 - step
        case .bigger: frame = window.insetBy(dx: -window.width * step / 2, dy: -window.height * step / 2)
        case .smaller: frame = window.insetBy(dx: window.width * step / 2, dy: window.height * step / 2)
        }
        // Kept on the display, by moving it before making it any smaller.
        frame.size = CGSize(width: min(frame.width, usable.width), height: min(frame.height, usable.height))
        frame.origin.x = max(usable.minX, min(frame.minX, usable.maxX - frame.width))
        frame.origin.y = max(usable.minY, min(frame.minY, usable.maxY - frame.height))
        return frame
    }
}
