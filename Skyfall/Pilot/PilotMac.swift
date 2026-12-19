import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import IOKit

/// What macOS itself can tell Pilot, so Claude doesn't have to work it out from a picture: the menus
/// of the app in front with their shortcuts and ticks, the open windows, and how this Mac is set up.
///
/// The same rule as the engines: nothing in here may be about one particular app, site or task.

// MARK: - Menus

/// One entry in an app's menus.
struct PilotMenuItem: @unchecked Sendable {
    var title: String
    /// Written the way the key tool takes it, "cmd+shift+7".
    var shortcut: String?
    var ticked = false
    var enabled = true
    var children: [PilotMenuItem] = []
    let id = UUID()
    fileprivate var element: AXUIElement?

    /// Where it is on screen, while the menu it's in is open.
    var frame: CGRect? {
        guard let element, let frame = PilotArranger.frame(of: element), frame.width > 1, frame.height > 1 else { return nil }
        return frame
    }

    init(_ title: String, shortcut: String? = nil, ticked: Bool = false, enabled: Bool = true, _ children: [PilotMenuItem] = []) {
        self.title = title
        self.shortcut = shortcut
        self.ticked = ticked
        self.enabled = enabled
        self.children = children
    }
}

enum PilotMenus {
    /// Longer menus (history, bookmarks, recent files) are somebody's data, not commands.
    static let longestMenu = 40, longestSubmenu = 16, longestTitle = 48

    // MARK: Reading

    /// The front app's menus, as far as they can be read in `limit` seconds. Nothing opens on screen.
    /// Call it off the main thread: the app has to answer for every entry.
    /// `only` reads just the menu with that name, if there is one.
    static func read(_ pid: pid_t, within limit: TimeInterval = 0.4, only: String? = nil) -> [PilotMenuItem] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = element(app, kAXMenuBarAttribute) else { return [] }
        let deadline = Date().addingTimeInterval(limit)
        // The first one belongs to macOS: sleep, restart, recent items.
        return children(of: bar).dropFirst().compactMap { top in
            guard Date() < deadline, var item = item(top), only.map({ plain($0) == plain(item.title) }) ?? true else { return nil }
            item.children = entries(of: top, depth: 1, until: deadline)
            return item
        }
    }

    private static func entries(of parent: AXUIElement, depth: Int, until deadline: Date) -> [PilotMenuItem] {
        guard depth <= 3, Date() < deadline, let menu = children(of: parent).first else { return [] }
        return children(of: menu).prefix((depth == 1 ? longestMenu : longestSubmenu) + 1).compactMap { entry in
            guard Date() < deadline, var item = item(entry) else { return nil }
            item.children = entries(of: entry, depth: depth + 1, until: deadline)
            return item
        }
    }

    private static let attributes = [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar", "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdVirtualKey"]

    private static func item(_ element: AXUIElement) -> PilotMenuItem? {
        var found: CFArray?
        guard PilotAccessibility.mayRead(element) else { return nil }
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &found) == .success, let values = found as? [Any], values.count == attributes.count,
              let title = values[0] as? String, !title.isEmpty else { return nil }
        var item = PilotMenuItem(title, shortcut: shortcut(values[3] as? String, modifiers: values[4] as? Int, key: values[5] as? Int),
                                 ticked: (values[2] as? String)?.isEmpty == false, enabled: values[1] as? Bool ?? true)
        item.element = element
        return item
    }

    /// "cmd+shift+7". Menus say which modifiers go with a key in bits: shift, option, control, and
    /// one for "without cmd".
    static func shortcut(_ character: String?, modifiers: Int?, key: Int?) -> String? {
        let bits = modifiers ?? 0
        let name: String
        if let character = character?.trimmingCharacters(in: .whitespacesAndNewlines), !character.isEmpty, character.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 0xF700 && $0.value != 127 }) {
            name = character.lowercased()
        } else if let key, key > 0, let special = PilotSystemKeys.names[key] {
            name = special
        } else {
            return nil
        }
        return (bits & 8 == 0 ? "cmd+" : "") + (bits & 4 != 0 ? "ctrl+" : "") + (bits & 2 != 0 ? "alt+" : "") + (bits & 1 != 0 ? "shift+" : "") + name
    }

    // MARK: Telling

    /// Every menu on a line of its own, in as few words as possible.
    static func listing(_ menus: [PilotMenuItem]) -> String {
        func text(_ item: PilotMenuItem, _ depth: Int) -> String {
            var text = (item.ticked ? "✓" : "") + item.title.prefix(longestTitle) + (item.shortcut.map { " \($0)" } ?? "")
            if !item.children.isEmpty { text += " > (" + list(item.children, depth + 1) + ")" }
            return text
        }
        func list(_ items: [PilotMenuItem], _ depth: Int) -> String {
            let most = depth == 1 ? longestMenu : longestSubmenu
            return items.prefix(most).map { text($0, depth) }.joined(separator: ", ") + (items.count > most ? ", and more" : "")
        }
        return menus.filter { !$0.children.isEmpty }.map { "\($0.title): " + list($0.children, 1) }.joined(separator: "\n")
    }

    // MARK: Choosing

    static func plain(_ title: String) -> String {
        var text = title.lowercased().trimmingCharacters(in: .whitespaces)
        for dots in ["…", "..."] where text.hasSuffix(dots) { text.removeLast(dots.count) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Where `path` leads. The last name is what counts: the ones before it only have to hold it.
    static func find(_ path: [String], in menus: [PilotMenuItem]) -> PilotMenuItem? {
        guard let last = path.last.map(plain), !last.isEmpty else { return nil }
        var level = menus
        for name in path.dropLast() {
            if let next = level.first(where: { plain($0.title) == plain(name) }) { level = next.children }
        }
        func everything(_ items: [PilotMenuItem]) -> [PilotMenuItem] { items + items.flatMap { everything($0.children) } }
        if let here = level.first(where: { plain($0.title) == last && $0.children.isEmpty }) { return here }
        let below = everything(level).filter { $0.children.isEmpty }
        if let exact = below.first(where: { plain($0.title) == last }) { return exact }
        // "Save As" for "Save As Template…", but only if there's no choice to make.
        let like = below.filter { plain($0.title).hasPrefix(last) }
        return like.count == 1 ? like[0] : nil
    }

    /// The way to the item `path` leads to in the app's real menus, from the menu bar to the item
    /// itself, which is last. Call it off the main thread.
    static func locate(_ path: [String], in pid: pid_t) -> Result<[PilotMenuItem], PilotClaudeAction.Unreadable> {
        var menus = path.count > 1 ? read(pid, within: 1, only: path[0]) : []
        if find(path, in: menus) == nil { menus = read(pid, within: 1.5) }
        return locate(path, in: menus).map { trail(to: $0, in: menus) }
    }

    /// The menus to go through to get to `item`, and the item.
    static func trail(to item: PilotMenuItem, in menus: [PilotMenuItem]) -> [PilotMenuItem] {
        for menu in menus {
            if menu.id == item.id { return [menu] }
            let rest = trail(to: item, in: menu.children)
            if !rest.isEmpty { return [menu] + rest }
        }
        return []
    }

    static func locate(_ path: [String], in menus: [PilotMenuItem]) -> Result<PilotMenuItem, PilotClaudeAction.Unreadable> {
        func no(_ reason: String) -> Result<PilotMenuItem, PilotClaudeAction.Unreadable> { .failure(.init(reason: reason)) }
        guard !menus.isEmpty else { return no("This app doesn't let its menus be read. Use a shortcut or click them.") }
        guard let item = find(path, in: menus) else {
            let place = path.count > 1 ? menus.first { plain($0.title) == plain(path[0]) } : nil
            let names = (place.map { $0.children.map(\.title) } ?? menus.map(\.title)).prefix(longestMenu).joined(separator: ", ")
            return no("There's no “\(path.joined(separator: " > "))”. " + (place.map { "“\($0.title)” has: " } ?? "The menus are: ") + names + ".")
        }
        return usable(item)
    }

    private static func usable(_ item: PilotMenuItem) -> Result<PilotMenuItem, PilotClaudeAction.Unreadable> {
        item.enabled ? .success(item) : .failure(.init(reason: "“\(item.title)” is greyed out right now. That usually means another part of the window has the keyboard: click inside the part it's for, then try it again."))
    }

    /// Chooses a menu item without the mouse, whether its menu is open or not. Call it off the main thread.
    static func choose(_ item: PilotMenuItem) -> (ok: Bool, detail: String?) {
        guard let element = item.element, PilotAccessibility.mayRead(element) else { return (false, "“\(item.title)” couldn't be chosen.") }
        AXUIElementSetMessagingTimeout(element, 1)
        switch AXUIElementPerformAction(element, kAXPressAction as CFString) {
        // An app that opens a dialog only answers once that closes.
        case .success, .cannotComplete: break
        default: return (false, "“\(item.title)” couldn't be chosen. Use its shortcut or click it.")
        }
        return (true, nil)
    }

    // MARK: Accessibility

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard PilotAccessibility.mayRead(parent) else { return nil }
        guard AXUIElementCopyAttributeValue(parent, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func children(of parent: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard PilotAccessibility.mayRead(parent) else { return [] }
        guard AXUIElementCopyAttributeValue(parent, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }
}

// MARK: - Windows

/// A window on screen, or a thumbnail that Stage Manager has put aside.
struct PilotWindowInfo: Equatable {
    var app: String
    var pid: pid_t
    var title: String
    var bounds: CGRect
    var putAside = false
}

enum PilotArranger {
    /// "Windows, front first: Paper “Letter” [39, 40, 716, 596]". `pixels` turns points on the
    /// display into the screenshot's.
    static func listing(_ windows: [PilotWindowInfo], pixels: (CGRect) -> CGRect) -> String {
        func text(_ window: PilotWindowInfo) -> String {
            let title = window.title.isEmpty || window.title == window.app ? "" : " “\(window.title.prefix(40))”"
            return "\(window.app)\(title) \(corners(pixels(window.bounds)))"
        }
        let open = windows.filter { !$0.putAside }.prefix(10), aside = windows.filter(\.putAside).prefix(8)
        return "Windows, front first: " + (open.isEmpty ? "none" : open.map(text).joined(separator: "; ")) + "."
            + (aside.isEmpty ? "" : " Put aside by Stage Manager, as thumbnails: " + aside.map(text).joined(separator: "; ") + ".")
    }

    static func corners(_ r: CGRect) -> String { "[\(Int(r.minX.rounded())), \(Int(r.minY.rounded())), \(Int(r.maxX.rounded())), \(Int(r.maxY.rounded()))]" }

    /// A window that can be moved, and where it is.
    struct Held: @unchecked Sendable {
        fileprivate var element: AXUIElement
        var frame: CGRect
    }

    /// Takes hold of one of the app's windows and puts it in front of its others. Call it off the
    /// main thread, like everything here that asks the app.
    static func hold(_ pid: pid_t, window title: String?) -> Result<Held, PilotClaudeAction.Unreadable> {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var value: CFTypeRef?
        guard PilotAccessibility.mayRead(app), AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success, let windows = value as? [AXUIElement], !windows.isEmpty else {
            return .failure(.init(reason: "It has no window that can be moved."))
        }
        func text(_ element: AXUIElement, _ name: String) -> String? { copy(element, name) as? String }
        var window = windows.first { text($0, kAXSubroleAttribute) == kAXStandardWindowSubrole } ?? windows[0]
        if let main = copy(app, kAXMainWindowAttribute), CFGetTypeID(main) == AXUIElementGetTypeID() { window = main as! AXUIElement }
        if let title, !title.isEmpty {
            guard let named = windows.first(where: { text($0, kAXTitleAttribute)?.localizedCaseInsensitiveContains(title) == true }) else {
                return .failure(.init(reason: "It has no window called “\(title)”. It has: " + windows.compactMap { text($0, kAXTitleAttribute) }.filter { !$0.isEmpty }.prefix(10).joined(separator: ", ") + "."))
            }
            window = named
        }
        if copy(window, "AXFullScreen") as? Bool == true { return .failure(.init(reason: "That window is full screen. Take it out of full screen first.")) }
        if copy(window, kAXMinimizedAttribute) as? Bool == true { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard let frame = frame(of: window) else { return .failure(.init(reason: "That window doesn't let itself be moved.")) }
        return .success(Held(element: window, frame: frame))
    }

    /// One part of the way there, as a hand does it: by the title bar, or by the corner.
    struct Leg: Equatable {
        enum Grip: Equatable { case title, corner }
        var grip: Grip
        var from: CGRect
        var to: CGRect

        /// Where the cursor holds the window when it is at `frame`.
        func hand(on frame: CGRect) -> CGPoint {
            grip == .title ? CGPoint(x: frame.midX, y: frame.minY + 12) : CGPoint(x: frame.maxX - 2, y: frame.maxY - 2)
        }

        /// `t` from 0 to 1, starting and stopping gently.
        func frame(at t: Double) -> CGRect {
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
            return CGRect(x: between(from.minX, to.minX), y: between(from.minY, to.minY), width: between(from.width, to.width), height: between(from.height, to.height))
        }

        /// As long as a quick drag with the mouse takes.
        var seconds: Double {
            let a = hand(on: from), b = hand(on: to)
            return min(max(hypot(b.x - a.x, b.y - a.y) / 2400, 0.18), 0.35)
        }
    }

    /// The way from one place to another: by the title bar when it moves, sizing on the way, or by the
    /// corner when it stays where it is.
    static func legs(from: CGRect, to: CGRect) -> [Leg] {
        let moves = hypot(to.minX - from.minX, to.minY - from.minY) > 3
        let sizes = abs(to.width - from.width) > 3 || abs(to.height - from.height) > 3
        return moves || sizes ? [Leg(grip: moves ? .title : .corner, from: from, to: to)] : []
    }

    /// One step of the way.
    static func carry(_ window: Held, by leg: Leg, to frame: CGRect) {
        if leg.grip == .title { set(window.element, kAXPositionAttribute, frame.origin) }
        if leg.from.size != leg.to.size { set(window.element, kAXSizeAttribute, frame.size) }
    }

    /// Puts it exactly in `area`. Returns where it ended up, since apps have their own smallest
    /// sizes, or nil if it doesn't let itself be moved.
    static func settle(_ window: Held, in area: CGRect) -> CGRect? {
        func isThere(_ frame: CGRect) -> Bool {
            abs(frame.minX - area.minX) < 12 && abs(frame.minY - area.minY) < 12 && abs(frame.width - area.width) < 12 && abs(frame.height - area.height) < 12
        }
        var now: CGRect?, worked = false
        // Some apps, such as browsers, now and then ignore a new size, or take it a moment later. One that ends up
        // in the same place again can't go any nearer.
        for attempt in 0..<3 {
            if attempt > 0 {
                usleep(150_000)
                let before = now
                if let before, let again = frame(of: window.element), abs(again.minX - before.minX) < 2, abs(again.minY - before.minY) < 2, abs(again.width - before.width) < 2, abs(again.height - before.height) < 2, attempt > 1 { return again }
            }
            // A window can't grow past the edge of the screen, so it goes there first, and again after.
            let first = set(window.element, kAXPositionAttribute, area.origin)
            let sized = set(window.element, kAXSizeAttribute, area.size), moved = set(window.element, kAXPositionAttribute, area.origin)
            worked = worked || first || sized || moved
            now = frame(of: window.element)
            if let frame = now, isThere(frame) { return frame }
            usleep(100_000)
            now = frame(of: window.element)
            if let frame = now, isThere(frame) { return frame }
        }
        return worked ? now ?? area : now
    }

    @discardableResult
    private static func set(_ window: AXUIElement, _ name: String, _ origin: CGPoint) -> Bool {
        var origin = origin
        return AXValueCreate(.cgPoint, &origin).map { AXUIElementSetAttributeValue(window, name as CFString, $0) == .success } ?? false
    }

    @discardableResult
    private static func set(_ window: AXUIElement, _ name: String, _ size: CGSize) -> Bool {
        var size = size
        return AXValueCreate(.cgSize, &size).map { AXUIElementSetAttributeValue(window, name as CFString, $0) == .success } ?? false
    }

    private static func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard PilotAccessibility.mayRead(element) else { return nil }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    fileprivate static func frame(of window: AXUIElement) -> CGRect? {
        guard let place = copy(window, kAXPositionAttribute), let extent = copy(window, kAXSizeAttribute),
              CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

// MARK: - This Mac

enum PilotSystemKeys {
    /// Keys that don't write a character, by key code, named the way the key tool takes them.
    static let names: [Int: String] = [
        kVK_Space: "space", kVK_Return: "return", kVK_ANSI_KeypadEnter: "enter", kVK_Tab: "tab", kVK_Escape: "escape", kVK_Delete: "backspace", kVK_ForwardDelete: "forwarddelete",
        kVK_LeftArrow: "left", kVK_RightArrow: "right", kVK_UpArrow: "up", kVK_DownArrow: "down", kVK_Home: "home", kVK_End: "end", kVK_PageUp: "pageup", kVK_PageDown: "pagedown",
        kVK_F1: "f1", kVK_F2: "f2", kVK_F3: "f3", kVK_F4: "f4", kVK_F5: "f5", kVK_F6: "f6", kVK_F7: "f7", kVK_F8: "f8", kVK_F9: "f9", kVK_F10: "f10", kVK_F11: "f11", kVK_F12: "f12"
    ]

    /// macOS's own shortcuts, by the number it keeps them under, with the keys they come with.
    static let standard: [(id: Int, name: String, keys: String)] = [
        (32, "Mission Control", "ctrl+up"), (33, "all windows of one app", "ctrl+down"), (36, "show the desktop", "f11"),
        (79, "one desktop to the left", "ctrl+left"), (81, "one desktop to the right", "ctrl+right"),
        (27, "the app's next window", "cmd+`"), (52, "hide or show the Dock", "cmd+alt+d"), (64, "system search", "cmd+space"),
        (28, "picture of the screen", "cmd+shift+3"), (30, "picture of an area", "cmd+shift+4"), (184, "screenshot options", "cmd+shift+5")
    ]

    /// What this user switched off or put on other keys. `saved` is macOS's own list of changes.
    static func changes(_ saved: [String: Any]) -> [String] {
        standard.compactMap { shortcut in
            guard let entry = saved[String(shortcut.id)] as? [String: Any] else { return nil }
            if (entry["enabled"] as? NSNumber)?.boolValue == false { return "\(shortcut.name) is off (normally \(shortcut.keys))" }
            guard let keys = ((entry["value"] as? [String: Any])?["parameters"] as? [NSNumber])?.map(\.intValue), keys.count == 3, let now = combination(keys), now != shortcut.keys else { return nil }
            return "\(shortcut.name) is \(now)"
        }
    }

    /// From [character, key code, modifiers].
    static func combination(_ keys: [Int]) -> String? {
        guard let name = names[keys[1]] ?? (keys[0] > 32 && keys[0] < 127 ? String(UnicodeScalar(UInt8(keys[0]))).lowercased() : nil) else { return nil }
        let flags = CGEventFlags(rawValue: UInt64(keys[2]))
        return (flags.contains(.maskCommand) ? "cmd+" : "") + (flags.contains(.maskControl) ? "ctrl+" : "") + (flags.contains(.maskAlternate) ? "alt+" : "")
            + (flags.contains(.maskShift) ? "shift+" : "") + name
    }
}

enum PilotThisMac {
    struct Setup: Equatable {
        var model: String
        var version: String
        var stageManager: Bool
        var dock: String
        var dockHides: Bool
        var language: String
        var screens: Int
        var changedShortcuts: [String]
    }

    /// `usable` is the part of the screen windows can fill, in the screenshot's pixels.
    static func describe(_ setup: Setup, usable: CGRect) -> String {
        var lines = ["This Mac: \(setup.model), macOS \(setup.version), \(setup.screens == 1 ? "one screen" : "\(setup.screens) screens (you work on one of them)"), \(setup.language).",
                     "The Dock is at the \(setup.dock)\(setup.dockHides ? " and hides itself" : ""). Windows can fill \(PilotArranger.corners(usable))."]
        if setup.stageManager {
            lines.append("Stage Manager is on: opening or switching to an app shows it alone, and puts the windows in the middle aside as thumbnails at the edge. `place_window` brings a window that's aside in next to the others. To go to a window that's in the middle already, click it.")
        }
        if !setup.changedShortcuts.isEmpty { lines.append("System shortcuts changed by the user: " + setup.changedShortcuts.joined(separator: "; ") + ".") }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func setup() -> Setup {
        func setting(_ key: String, _ domain: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, domain as CFString) }
        func isOn(_ key: String, _ domain: String) -> Bool { (setting(key, domain) as? NSNumber)?.boolValue ?? false }
        for domain in ["com.apple.WindowManager", "com.apple.dock", "com.apple.symbolichotkeys"] { CFPreferencesAppSynchronize(domain as CFString) }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return Setup(model: model, version: "\(version.majorVersion).\(version.minorVersion)", stageManager: isOn("GloballyEnabled", "com.apple.WindowManager"),
                     dock: setting("orientation", "com.apple.dock") as? String ?? "bottom", dockHides: isOn("autohide", "com.apple.dock"),
                     language: Locale.current.localizedString(forIdentifier: Locale.current.identifier) ?? Locale.current.identifier, screens: max(1, NSScreen.screens.count),
                     changedShortcuts: PilotSystemKeys.changes(setting("AppleSymbolicHotKeys", "com.apple.symbolichotkeys") as? [String: Any] ?? [:]))
    }

    /// "iMac (24-inch, M1, 2021)".
    static let model: String = {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        defer { if product != 0 { IOObjectRelease(product) } }
        if product != 0, let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data,
           let name = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters), !name.isEmpty { return name }
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()
}

/// What Claude has been told about the Mac in this job, so only news is sent.
struct PilotSituation: Equatable, Sendable {
    var windows = ""
    /// The apps whose menus it has.
    var menusOf: Set<String> = []
    /// What it was told is drawn on the screen.
    var drawn = ""

    /// What's new. `menus` is the list for `app`, the one in front. `drawn` is the list of drawings, when
    /// there are any or were. Remembers it.
    mutating func news(windows: String, app: String, menus: String, drawn: String? = nil) -> String? {
        var news: [String] = []
        if windows != self.windows { news.append(windows) }
        self.windows = windows
        if let drawn, drawn != self.drawn {
            news.append(drawn)
            self.drawn = drawn
        }
        if !menus.isEmpty, menusOf.insert(app).inserted { news.append("The menus of \(app), with shortcuts, and ✓ where something is on:\n\(menus)") }
        return news.isEmpty ? nil : news.joined(separator: "\n\n")
    }
}
