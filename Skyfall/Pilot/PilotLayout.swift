import AppKit
import CoreGraphics

/// Where Pilot's on-screen pieces go. Pure functions on global CoreGraphics rects (top-left
/// origin), so they can be tested without windows.
enum PilotLayout {
    // MARK: Capsule

    /// The part of the capsule window that's actually drawn (the pill), centred at the top of
    /// the window, or at the bottom when it sits low (`low`). Used to keep it on screen and out of
    /// the reply card's way.
    static let capsuleVisibleSize = CGSize(width: 220, height: 40)
    /// The pill's distance from the window's edge (the view's padding).
    static let capsuleInset: CGFloat = 6
    /// The pill's height.
    static let pillHeight: CGFloat = 32
    /// Room between the pill and the bottom of the screen, or the top of the Dock.
    static let capsuleBottomGap: CGFloat = 14

    /// The drawn part of a capsule window, in the window's own coordinate space (AppKit).
    static func capsuleVisibleRect(windowFrame frame: CGRect, low: Bool = false) -> CGRect {
        CGRect(
            x: frame.midX - capsuleVisibleSize.width / 2,
            y: low ? frame.minY : frame.maxY - capsuleVisibleSize.height,
            width: capsuleVisibleSize.width,
            height: capsuleVisibleSize.height
        )
    }

    /// Moves a capsule window origin (AppKit) so its drawn part stays fully on `screen`.
    static func clampCapsuleOrigin(_ origin: CGPoint, windowSize size: CGSize, screen: CGRect, low: Bool = false) -> CGPoint {
        let visible = capsuleVisibleSize
        let minX = screen.minX - (size.width - visible.width) / 2
        let maxX = screen.maxX - (size.width + visible.width) / 2
        let minY = low ? screen.minY : screen.minY + visible.height - size.height
        let maxY = low ? screen.maxY - visible.height : screen.maxY - size.height
        return CGPoint(x: min(max(origin.x, minX), maxX), y: min(max(origin.y, minY), maxY))
    }

    /// How far a window's origin moves when the pill goes from its top to its bottom (or back,
    /// negated) so that the pill itself stays where it is on screen.
    static func capsuleFlip(windowHeight: CGFloat) -> CGFloat {
        windowHeight - 2 * capsuleInset - pillHeight
    }

    /// The Dock, as set in System Settings.
    struct Dock: Equatable {
        var edge = "bottom"
        var hides = false
        var iconSize: CGFloat = 48
        var magnifies = false
        var magnifiedSize: CGFloat = 128

        static func current() -> Dock {
            let domain = "com.apple.dock" as CFString
            CFPreferencesAppSynchronize(domain)
            func value(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, domain) }
            var dock = Dock()
            if let edge = value("orientation") as? String { dock.edge = edge }
            dock.hides = (value("autohide") as? Bool) ?? false
            if let size = (value("tilesize") as? NSNumber)?.doubleValue, size > 0 { dock.iconSize = size }
            dock.magnifies = (value("magnification") as? Bool) ?? false
            if let size = (value("largesize") as? NSNumber)?.doubleValue, size > 0 { dock.magnifiedSize = size }
            return dock
        }
    }

    /// How much of the bottom of a screen the Dock can take (AppKit points), so the pill sits
    /// clear of it: showing or hiding itself until the pointer reaches it, with icons that grow
    /// under the pointer counted. Nothing when it's at the side or on another screen.
    ///
    /// A Dock that's always there is measured: it's what the screen's usable area leaves out at
    /// the bottom. One that hides leaves out only a thin strip (on the screen it's on), so its
    /// height is worked out from its icon size: 26 pt more, measured on a Dock at the side.
    static func dockRoomAtBottom(frame: CGRect, visible: CGRect, dock: Dock, onlyScreen: Bool) -> CGFloat {
        guard dock.edge == "bottom" else { return 0 }
        let leftOut = visible.minY - frame.minY
        let grows = dock.magnifies ? max(0, dock.magnifiedSize - dock.iconSize) : 0
        if !dock.hides { return leftOut >= 10 ? leftOut + grows : 0 }
        return leftOut > 0 || onlyScreen ? dock.iconSize + 26 + grows : 0
    }

    /// Where the capsule window goes by default (AppKit): the pill at the bottom of the screen,
    /// in the middle of the area windows use, just clear of the Dock.
    static func capsuleHome(frame: CGRect, visible: CGRect, dockRoom: CGFloat, windowSize size: CGSize) -> CGPoint {
        CGPoint(x: visible.midX - size.width / 2, y: frame.minY + dockRoom + capsuleBottomGap - capsuleInset)
    }

    // MARK: Reply card

    static let bubbleMaxWidth: CGFloat = 300
    static let bubbleFontSize: CGFloat = 13
    static let bubblePadding = CGSize(width: 12, height: 9)
    /// Room on the right for the card's close button.
    static let bubbleCloseRoom: CGFloat = 20
    static let bubbleLineSpacing: CGFloat = 2

    /// The card's size for `text`: as narrow as the text allows, never wider than the cap.
    static func bubbleSize(for text: String, fontSize: CGFloat = bubbleFontSize, maxWidth: CGFloat = bubbleMaxWidth) -> CGSize {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = bubbleLineSpacing
        let inner = max(40, maxWidth - bubblePadding.width * 2 - bubbleCloseRoom)
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: inner, height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: paragraph]
        )
        return CGSize(
            width: ceil(min(inner, rect.width)) + bubblePadding.width * 2 + bubbleCloseRoom + 2,
            height: ceil(rect.height) + bubblePadding.height * 2
        )
    }

    /// Picks where the reply card goes: near the capsule (or the point it's about) where it
    /// covers the least of what matters: Pilot's cursor, your pointer, drawings, where Pilot just
    /// clicked, and the middle of the screen where the main content usually is.
    static func bubbleOrigin(size: CGSize, display: CGRect, capsule: CGRect?, near anchor: CGPoint?, avoid: [CGRect]) -> CGPoint {
        let margin: CGFloat = 14
        let gap: CGFloat = 10
        var candidates: [CGPoint] = []
        if let anchor {
            candidates += [
                CGPoint(x: anchor.x + 24, y: anchor.y - size.height - 12),
                CGPoint(x: anchor.x + 24, y: anchor.y + 24),
                CGPoint(x: anchor.x - size.width - 24, y: anchor.y - size.height - 12),
                CGPoint(x: anchor.x - size.width - 24, y: anchor.y + 24)
            ]
        }
        if let capsule {
            candidates += [
                CGPoint(x: capsule.midX - size.width / 2, y: capsule.maxY + gap),
                CGPoint(x: capsule.midX - size.width / 2, y: capsule.minY - gap - size.height),
                CGPoint(x: capsule.maxX + gap, y: capsule.minY + 8),
                CGPoint(x: capsule.minX - gap - size.width, y: capsule.minY + 8)
            ]
        }
        let top = display.minY + 40
        let bottom = display.maxY - size.height - 70
        candidates += [
            CGPoint(x: display.maxX - size.width - margin, y: top),
            CGPoint(x: display.minX + margin, y: top),
            CGPoint(x: display.maxX - size.width - margin, y: bottom),
            CGPoint(x: display.minX + margin, y: bottom)
        ]

        let centre = display.insetBy(dx: display.width * 0.25, dy: display.height * 0.2)
        let home = anchor ?? capsule.map { CGPoint(x: $0.midX, y: $0.maxY) } ?? CGPoint(x: display.midX, y: display.minY)
        func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let i = a.intersection(b)
            return i.isNull ? 0 : i.width * i.height
        }
        var best = candidates[0]
        var bestScore = CGFloat.greatestFiniteMagnitude
        for raw in candidates {
            let x = min(max(raw.x, display.minX + margin), display.maxX - size.width - margin)
            let y = min(max(raw.y, display.minY + margin), display.maxY - size.height - margin)
            let rect = CGRect(x: x, y: y, width: size.width, height: size.height)
            var score: CGFloat = 0
            if let capsule { score += overlap(rect, capsule.insetBy(dx: -6, dy: -6)) * 20 }
            if let anchor { score += overlap(rect, CGRect(x: anchor.x - 20, y: anchor.y - 20, width: 40, height: 40)) * 20 }
            for area in avoid { score += overlap(rect, area) * 4 }
            score += overlap(rect, centre) * 0.6
            // Prefer staying close to where the user is already looking.
            score += hypot(rect.midX - home.x, rect.midY - home.y) * size.height * 0.15
            if score < bestScore {
                bestScore = score
                best = CGPoint(x: x, y: y)
            }
        }
        return best
    }

    // MARK: Drawings

    /// The area a drawing (and its label) takes on screen, padded so it's easy to hover.
    static func hitRect(for shape: PilotScreenShape, label: String?) -> CGRect {
        var rect: CGRect
        var labelAt: CGPoint?
        switch shape {
        case .box(let box):
            rect = box
            labelAt = CGPoint(x: box.midX, y: box.minY - 22)
        case .circle(let center, let radius):
            rect = CGRect(x: center.x - radius * 1.16, y: center.y - radius * 0.98, width: radius * 2.32, height: radius * 1.96)
            labelAt = CGPoint(x: center.x, y: center.y - radius - 22)
        case .arrow(let from, let to):
            let midX: CGFloat = (from.x + to.x) / 2 + (to.y - from.y) * 0.12
            let midY: CGFloat = (from.y + to.y) / 2 - (to.x - from.x) * 0.12
            let minX: CGFloat = min(from.x, to.x, midX), maxX: CGFloat = max(from.x, to.x, midX)
            let minY: CGFloat = min(from.y, to.y, midY), maxY: CGFloat = max(from.y, to.y, midY)
            rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            labelAt = CGPoint(x: from.x, y: from.y - 20)
        case .label(let at):
            rect = CGRect(x: at.x - 70, y: at.y - 16, width: 140, height: 32)
        case .ring(let box):
            rect = box
        case .line(let from, let to):
            rect = CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y)).insetBy(dx: -4, dy: -4)
        case .card(let box), .list(let box, _, _):
            return box.insetBy(dx: -6, dy: -6)
        }
        if let labelAt, let label, !label.isEmpty {
            let width = CGFloat(label.count) * 8.5 + 24
            rect = rect.union(CGRect(x: labelAt.x - width / 2, y: labelAt.y - 15, width: width, height: 30))
        }
        return rect.insetBy(dx: -14, dy: -14)
    }

    /// Where the clear button sits for a drawing: on the top-right corner of its area, inside the
    /// display (AppKit doesn't matter here: global coordinates, button centre).
    static func clearButtonCentre(for hit: CGRect, display: CGRect) -> CGPoint {
        let x = min(max(hit.maxX - 10, display.minX + 16), display.maxX - 16)
        let y = min(max(hit.minY + 10, display.minY + 16), display.maxY - 16)
        return CGPoint(x: x, y: y)
    }

    // MARK: Full screen

    /// True when the front app's main window covers the whole display (a full-screen app, video
    /// or game), so the capsule would sit on top of its content.
    @MainActor
    static func frontmostIsFullScreen(on display: CGRect) -> Bool {
        guard let app = PilotWindows.frontApp,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  bounds.intersects(display) else { continue }
            return covers(bounds, display)
        }
        return false
    }

    static func covers(_ window: CGRect, _ display: CGRect) -> Bool {
        abs(window.minX - display.minX) < 2 && abs(window.minY - display.minY) < 2
            && abs(window.width - display.width) < 2 && abs(window.height - display.height) < 2
    }
}


// MARK: - Spotlight

/// How to open Spotlight on this Mac, as a person would.
enum PilotSpotlight {
    /// The dedicated Spotlight key (the magnifier on F4 of Apple keyboards). It opens Spotlight
    /// even when the keyboard shortcut is off, for example because ⌘Space runs another launcher.
    static let spotlightKey = (keyCode: CGKeyCode(177), flags: CGEventFlags.maskSecondaryFn)

    /// What to press to open Spotlight: the user's shortcut if it's on, else the F4 key. Never
    /// ⌘Space when that's turned off, since it may belong to another app.
    static func opener() -> (keyCode: CGKeyCode, flags: CGEventFlags) {
        shortcut() ?? spotlightKey
    }

    /// The "Show Spotlight search" shortcut from System Settings → Keyboard Shortcuts, or nil if
    /// the user turned it off. Default ⌘Space.
    static func shortcut(
        in hotKeys: [String: Any]? = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    ) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        guard let entry = hotKeys?["64"] as? [String: Any] else {
            return (CGKeyCode(49), .maskCommand) // never customised: the default ⌘Space
        }
        if let enabled = entry["enabled"] as? Bool, !enabled { return nil }
        if let enabled = entry["enabled"] as? Int, enabled == 0 { return nil }
        guard let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int], parameters.count >= 3 else {
            return (CGKeyCode(49), .maskCommand)
        }
        return (CGKeyCode(parameters[1]), flags(fromModifierMask: parameters[2]))
    }

    /// NSEvent-style modifier masks (as stored for symbolic hot keys) to CGEvent flags.
    static func flags(fromModifierMask mask: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if mask & 1 << 17 != 0 { flags.insert(.maskShift) }
        if mask & 1 << 18 != 0 { flags.insert(.maskControl) }
        if mask & 1 << 19 != 0 { flags.insert(.maskAlternate) }
        if mask & 1 << 20 != 0 { flags.insert(.maskCommand) }
        return flags
    }

    /// Clicks the Spotlight magnifier in the menu bar, if it's there.
    @MainActor
    static func pressMenuBarIcon() -> Bool {
        for app in NSWorkspace.shared.runningApplications where ["Spotlight", "ControlCenter", "SystemUIServer"].contains(app.localizedName ?? "") || app.bundleIdentifier == "com.apple.Spotlight" {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.15)
            var bar: AnyObject?
            guard AXUIElementCopyAttributeValue(element, "AXExtrasMenuBar" as CFString, &bar) == .success, let menuBar = bar else { continue }
            var children: AnyObject?
            guard AXUIElementCopyAttributeValue(menuBar as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
                  let items = children as? [AXUIElement] else { continue }
            for item in items {
                let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute].compactMap { attribute -> String? in
                    var value: AnyObject?
                    return AXUIElementCopyAttributeValue(item, attribute as CFString, &value) == .success ? value as? String : nil
                }.joined(separator: " ").lowercased()
                if label.contains("spotlight") {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    /// Whether Spotlight's search panel is on screen.
    static func isOpen() -> Bool { panelFrame() != nil }

    /// Spotlight's panel with its results, in global points.
    static func panelFrame() -> CGRect? {
        floatingWindows().first { isSearchPanel(bundleID: $0.bundleID, layer: $0.layer, alpha: $0.alpha, size: $0.bounds.size) }?.bounds
    }

    /// Spotlight's panel: a wide bar floating above normal windows. Since macOS 27 it belongs to
    /// the Siri app (com.apple.campo); before that, to Spotlight itself.
    static func isSearchPanel(bundleID: String?, layer: Int, alpha: Double, size: CGSize) -> Bool {
        ["com.apple.campo", "com.apple.Spotlight"].contains(bundleID ?? "")
            && layer > 0 && alpha > 0.1 && size.width > 300 && size.height > 35
    }

    /// What's floating on screen, for the log when Spotlight can't be recognised.
    static func floatingWindowSummary() -> String {
        floatingWindows().filter { $0.bounds.width > 200 && $0.bounds.height > 30 && $0.bundleID != Bundle.main.bundleIdentifier }
            .map { "\($0.bundleID ?? "?") layer \($0.layer) \(Int($0.bounds.width))×\(Int($0.bounds.height)) alpha \($0.alpha)" }
            .joined(separator: "; ")
    }

    private static func floatingWindows() -> [(bundleID: String?, layer: Int, alpha: Double, bounds: CGRect)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
            return (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, layer, (info[kCGWindowAlpha as String] as? Double) ?? 1, bounds)
        }
    }
}

// MARK: - Page loads

/// Whether a page Pilot just went to has arrived, judging by the browser window.
enum PilotPageLoad {
    /// Why the wait is over, or nil while the old page is still there.
    /// A redraw alone isn't proof: closing the address popup or blanking the old page redraws the
    /// window too. So after an address, an unchanged title only counts once the site has had time
    /// to show a new one (some sites keep their title from page to page).
    static func arrival(titleBefore: String?, titleNow: String?, redrawn: Double, sinceLeaving: TimeInterval, isAddress: Bool) -> String? {
        if PilotAccessibility.titleLooksLoading(titleNow) { return nil }
        if titleNow != titleBefore { return "new title" }
        guard redrawn >= 0.35 else { return nil }
        return !isAddress || sinceLeaving >= 2 ? "page redrawn, same title" : nil
    }
}

// MARK: - Windows

/// The on-screen window list, which every app answers instantly (unlike accessibility, which
/// some browsers barely support). Window names need Screen Recording, which Pilot has.
enum PilotWindows {
    private static func onScreen() -> [[String: Any]] {
        (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    }

    private static func isNormal(_ info: [String: Any]) -> Bool {
        (info[kCGWindowLayer as String] as? Int) == 0 && ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0.05
    }

    /// Whether a Stage Manager thumbnail is what's on top at this spot, so a click there reaches it. The
    /// thumbnails hide while a window covers the edge they're at.
    static func showsThumbnail(at spot: CGPoint) -> Bool {
        // Among windows on the ordinary layer: the Dock and others have screen-sized windows above them.
        for info in onScreen() where owner(info) != getpid() && isNormal(info) {
            let frame = bounds(info)
            if frame.contains(spot) { return isStageThumbnail(frame) }
        }
        return false
    }

    /// The windows at a spot, front first, for the log: owner, layer, alpha and place.
    static func describe(at spot: CGPoint) -> String {
        onScreen().filter { bounds($0).contains(spot) }.prefix(6).map { info in
            let b = bounds(info)
            return "\(info[kCGWindowOwnerName as String] as? String ?? "?") L\(info[kCGWindowLayer as String] as? Int ?? -1) a\(String(format: "%.2f", (info[kCGWindowAlpha as String] as? Double) ?? 1)) [\(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height))]"
        }.joined(separator: "; ")
    }

    /// Ordinary windows the app has on screen.
    static func windowCount(pid: pid_t) -> Int {
        realWindows().filter { owner($0) == pid }.count
    }

    private static func bounds(_ info: [String: Any]) -> CGRect {
        (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
    }

    /// Stage Manager lists its side thumbnails as ordinary windows, above the real ones. They're
    /// tiny, or parked off screen.
    static func isStageThumbnail(_ bounds: CGRect) -> Bool {
        (bounds.width < 220 && bounds.height < 220) || abs(bounds.minX) > 100_000
    }

    private static func owner(_ info: [String: Any]) -> pid_t? { info[kCGWindowOwnerPID as String] as? pid_t }

    /// Ordinary windows front to back, without Stage Manager's thumbnails.
    private static func realWindows() -> [[String: Any]] {
        onScreen().filter { isNormal($0) && !isStageThumbnail(bounds($0)) }
    }

    /// Every window in view, front first, Pilot's own left out.
    static func list() -> [PilotWindowInfo] {
        onScreen().compactMap { info in
            let frame = bounds(info)
            guard isNormal(info), let pid = owner(info), pid != getpid(), abs(frame.minX) < 100_000, frame.width > 40, frame.height > 40,
                  // Thumbnails are listed once for the app and once for Stage Manager itself.
                  let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { return nil }
            return PilotWindowInfo(app: app.localizedName ?? "?", pid: pid, title: info[kCGWindowName as String] as? String ?? "", bounds: frame, putAside: isStageThumbnail(frame))
        }
    }

    /// Whether a menu is open anywhere. Menus follow the pointer, so it shouldn't move meanwhile.
    static var menuIsOpen: Bool {
        onScreen().contains { ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow)) && owner($0) != getpid() && bounds($0).height > 20 }
    }

    /// Whether the topmost ordinary window on screen belongs to `pid`.
    static func appWindowIsInFront(pid: pid_t) -> Bool {
        realWindows().first.flatMap(owner) == pid
    }

    /// A message of macOS's own that's open, such as "The application is not open anymore". It belongs to
    /// none of the user's apps, so it isn't the front app's window though it's in front of it.
    static func systemMessage() -> CGRect? {
        let owners: Set = ["UserNotificationCenter", "CoreServicesUIAgent", "SecurityAgent", "coreauthd", "universalAccessAuthWarn"]
        return onScreen().first { info in
            guard let owner = info[kCGWindowOwnerName as String] as? String, owners.contains(owner), (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { return false }
            return bounds(info).width > 150 && bounds(info).height > 80
        }.map(bounds)
    }

    /// The part of the screen the user is working in: the front app's top window, with any menus,
    /// popups and dialogs it has open above it.
    static func frontArea() -> CGRect? {
        if let message = systemMessage() { return message }
        guard let pid = frontApp?.processIdentifier else { return nil }
        return frontArea(of: onScreen().filter { owner($0) == pid && !isStageThumbnail(bounds($0)) }.map { info in
            (bounds: bounds(info), layer: info[kCGWindowLayer as String] as? Int ?? 0, alpha: info[kCGWindowAlpha as String] as? Double ?? 1, title: info[kCGWindowName as String] as? String ?? "")
        })
    }

    /// Whether it's a window to work in, and not a small panel that belongs to one behind it, such as
    /// a browser's address popup. Those have no title. A real window may be much smaller than another
    /// one of the same app and still be the one that's in front.
    static func isMain(_ size: CGSize, title: String, largest: CGFloat) -> Bool {
        size.width * size.height >= largest * 0.45 || !title.isEmpty && size.width >= 220 && size.height >= 140
    }

    /// `windows` front to back.
    static func frontArea(of windows: [(bounds: CGRect, layer: Int, alpha: Double, title: String)]) -> CGRect? {
        // Menus are layer 101; things above that cover the whole screen or aren't for clicking.
        let visible = windows.filter { $0.alpha > 0.05 && (0...101).contains($0.layer) && $0.bounds.width > 20 && $0.bounds.height > 20 }
        let largest = visible.filter { $0.layer == 0 }.map { $0.bounds.width * $0.bounds.height }.max() ?? 0
        guard let main = visible.firstIndex(where: { $0.layer == 0 && isMain($0.bounds.size, title: $0.title, largest: largest) }) else { return nil }
        return visible[...main].reduce(CGRect.null) { $0.union($1.bounds) }
    }

    /// The front few windows, for the log when the wrong one is on top.
    static func summary() -> String {
        onScreen().prefix(6).map { info in
            let b = bounds(info)
            return "\(info[kCGWindowOwnerName as String] as? String ?? "?") layer \(info[kCGWindowLayer as String] as? Int ?? -1) \(Int(b.width))×\(Int(b.height))"
        }.joined(separator: "; ")
    }

    /// Background helpers that macOS sometimes reports as the front app while the user's app is
    /// the one on screen.
    static let helperApps: Set<String> = ["com.apple.universalcontrol", "com.apple.campo", "com.apple.Spotlight"]

    /// The app the user is really in: the front app, or the owner of the top window when the
    /// front app is only a helper.
    static var frontApp: NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        guard helperApps.contains(front?.bundleIdentifier ?? ""), let pid = realWindows().first.flatMap(owner),
              let app = NSRunningApplication(processIdentifier: pid) else { return front }
        return app
    }

    /// The title of the front app's main window. Small panels (a browser's address popup) are
    /// skipped, so the title only changes when the page or document does.
    @MainActor
    static func frontWindowTitle() -> String? {
        guard let pid = frontApp?.processIdentifier else { return nil }
        let windows = realWindows().filter { owner($0) == pid }
        let largest = windows.map { bounds($0).width * bounds($0).height }.max() ?? 0
        let window = windows.first { isMain(bounds($0).size, title: $0[kCGWindowName as String] as? String ?? "", largest: largest) }
        let name = window?[kCGWindowName as String] as? String
        return (name?.isEmpty ?? true) ? PilotAccessibility.frontWindowTitle() : name
    }

    /// Brings an app's window forward with accessibility (raise + frontmost), for when an app
    /// was activated but its window stayed behind another app's.
    @MainActor
    static func raiseWindows(of app: NSRunningApplication) {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.2)
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        var windows: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windows) == .success,
           let first = (windows as? [AXUIElement])?.first {
            AXUIElementPerformAction(first, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(first, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
    }
}
