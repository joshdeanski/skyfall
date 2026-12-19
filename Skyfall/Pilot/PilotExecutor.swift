import AppKit
import Foundation

// MARK: - Seams (so the executor can be tested without moving the real mouse)

@MainActor
protocol PilotInputDriving: AnyObject {
    var currentLocation: CGPoint { get }
    func move(to point: CGPoint, dragging button: CGMouseButton?) async throws
    func hover(at point: CGPoint) async throws
    func click(at point: CGPoint, button: PilotMouseButton, count: Int) async throws
    /// Press at the first point, move through the rest, release at the last.
    func drag(along points: [CGPoint]) async throws
    func scroll(dx: Int, dy: Int, at point: CGPoint?) async throws
    func type(_ text: String) async throws
    func paste(_ text: String) async throws
    func press(_ combo: String) async throws
    func releaseAll()
}

extension PilotInput: PilotInputDriving {}

/// Shapes after their coordinates have been mapped to global screen points.
enum PilotScreenShape: Equatable, Sendable {
    case box(CGRect)
    case circle(center: CGPoint, radius: CGFloat)
    case arrow(from: CGPoint, to: CGPoint)
    case label(at: CGPoint)
    /// A hand-drawn loop that fills this box.
    case ring(CGRect)
    case line(from: CGPoint, to: CGPoint)
    /// A card with the drawing's words in it, exactly here.
    case card(CGRect)
    /// A card with the drawing's words as its title, then items, some of them ticked.
    case list(CGRect, items: [String], ticked: Set<Int>)
}

@MainActor
protocol PilotPresenting: AnyObject {
    func showBubble(_ text: String, near point: CGPoint?)
    func showNote(_ text: String)
    func draw(_ shape: PilotScreenShape, label: String?)
    func clearDrawings()
    func applyStyle(_ style: PilotBubbleStyle)
    /// Shows a countdown before a risky action. Returns false if the user stopped it.
    func confirm(_ message: String, seconds: Double) async -> Bool
}

/// The app-level side effects (launching apps, opening links), separated for tests.
@MainActor
protocol PilotSystemActions: AnyObject {
    func openApplication(named name: String) async -> String?
    func openURL(_ url: URL) -> Bool
}

struct PilotCommandResult: Equatable, Sendable {
    var command: PilotCommand
    var succeeded: Bool
    var detail: String?
    var milliseconds: Int
    /// How Pilot knows it worked (what it saw change), for the session log.
    var evidence: String? = nil

    var logLine: String {
        "\(succeeded ? "ok" : "failed"): \(command.summary)" + (detail.map { " — \($0)" } ?? "")
    }
}

// MARK: - Executor

/// Runs commands one at a time, mapping image coordinates and element references to the screen.
@MainActor
final class PilotExecutor {
    let input: PilotInputDriving
    weak var presenter: PilotPresenting?
    weak var system: PilotSystemActions?
    /// Waits for the screen to stop changing (used by `wait settle`).
    var settle: (() async -> Void)?
    /// `wait N`: up to N ms, ending early once the screen has reacted and settled.
    var smartWait: ((Int) async -> Void)?
    /// Seconds of countdown before risky actions.
    var confirmationSeconds: Double = 3
    var safetyChecksEnabled = true

    /// The frame and element list the current batch refers to.
    var frame: PilotEncodedFrame?
    var scene: PilotScene?

    init(input: PilotInputDriving, presenter: PilotPresenting?, system: PilotSystemActions?) {
        self.input = input
        self.presenter = presenter
        self.system = system
    }

    func resolve(_ target: PilotTarget) -> CGPoint? {
        switch target {
        case .point(let p):
            guard let frame else { return p }
            return frame.screenPoint(fromImagePoint: p)
        case .element(let id):
            return scene?.element(id)?.center
        }
    }

    private func screenRect(_ rect: CGRect) -> CGRect {
        guard let frame else { return rect }
        let a = frame.screenPoint(fromImagePoint: rect.origin)
        let b = frame.screenPoint(fromImagePoint: CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// A drag's whole path in screen points: start, the points in between, end.
    func resolvePath(from: PilotTarget, to: PilotTarget, via: [PilotTarget]) -> [CGPoint]? {
        var points: [CGPoint] = []
        for target in [from] + via + [to] {
            guard let point = resolve(target) else { return nil }
            points.append(point)
        }
        return points
    }

    private func screenLength(_ value: CGFloat) -> CGFloat {
        guard let frame, frame.pixelSize.width > 0 else { return value }
        return value * frame.displayBounds.width / frame.pixelSize.width
    }

    func execute(_ command: PilotCommand) async -> PilotCommandResult {
        let started = ContinuousClock.now
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult {
            let elapsed = ContinuousClock.now - started
            let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            return PilotCommandResult(command: command, succeeded: ok, detail: detail, milliseconds: ms)
        }

        if safetyChecksEnabled, let reason = safetyReason(for: command) {
            let allowed = await presenter?.confirm(reason, seconds: confirmationSeconds) ?? true
            if !allowed { return result(false, "stopped by the user at the safety pause") }
        }

        do {
            switch command {
            case .move(let target):
                guard let point = resolve(target) else { return result(false, "unknown element \(target.summary)") }
                // An explicit move is usually to reveal something on hover (video controls, menus).
                try await input.hover(at: point)

            case .click(let target, let button, let count):
                let point: CGPoint
                if let target {
                    guard let resolved = resolve(target) else { return result(false, "unknown element \(target.summary)") }
                    point = resolved
                } else {
                    point = input.currentLocation
                }
                try await input.click(at: point, button: button, count: count)

            case .drag(let from, let to, let via):
                guard let path = resolvePath(from: from, to: to, via: via) else { return result(false, "unknown drag target") }
                try await input.drag(along: path)

            case .scroll(let direction, let amount, let at):
                let point = at.flatMap(resolve)
                switch direction {
                case .down: try await input.scroll(dx: 0, dy: amount, at: point)
                case .up: try await input.scroll(dx: 0, dy: -amount, at: point)
                case .right: try await input.scroll(dx: amount, dy: 0, at: point)
                case .left: try await input.scroll(dx: -amount, dy: 0, at: point)
                }

            case .type(let text, let into):
                if let into {
                    guard let point = resolve(into) else { return result(false, "unknown element \(into.summary)") }
                    try await input.click(at: point, button: .left, count: 1)
                    try await Task.sleep(for: .milliseconds(60))
                }
                try await input.type(text)

            case .paste(let text, let into):
                if let into {
                    guard let point = resolve(into) else { return result(false, "unknown element \(into.summary)") }
                    try await input.click(at: point, button: .left, count: 1)
                    try await Task.sleep(for: .milliseconds(60))
                }
                try await input.paste(text)

            case .key(let combo):
                try await input.press(combo)

            case .open(let name):
                if let error = await system?.openApplication(named: name) { return result(false, error) }

            case .openWindow(let raw):
                guard let url = PilotInstalledApps.webAddress(raw) else { return result(false, "bad URL") }
                guard system?.openURL(url) ?? false else { return result(false, "couldn't open the link") }

            case .openURL(let raw, _):
                guard let url = URL(string: raw), url.scheme != nil else { return result(false, "bad URL") }
                guard system?.openURL(url) ?? false else { return result(false, "couldn't open the link") }

            case .wait(let ms):
                if ms == 0 {
                    await settle?()
                } else if let smartWait {
                    await smartWait(ms)
                    try Task.checkCancellation()
                } else {
                    try await Task.sleep(for: .milliseconds(ms))
                }

            case .say(let text):
                presenter?.showBubble(text, near: nil)

            case .note(let text):
                presenter?.showNote(text)

            case .remember:
                // Kept by the brain in the conversation; nothing to do on screen.
                break

            case .draw(let shape, let label):
                switch shape {
                case .box(let rect):
                    presenter?.draw(.box(screenRect(rect)), label: label)
                case .circle(let center, let radius):
                    presenter?.draw(.circle(center: resolve(.point(center)) ?? center, radius: screenLength(radius)), label: label)
                case .arrow(let from, let to):
                    presenter?.draw(.arrow(from: resolve(.point(from)) ?? from, to: resolve(.point(to)) ?? to), label: label)
                case .label(let at):
                    presenter?.draw(.label(at: resolve(.point(at)) ?? at), label: label)
                case .highlight(let id):
                    guard let element = scene?.element(id) else { return result(false, "unknown element @\(id)") }
                    let padded = element.frame.insetBy(dx: -6, dy: -6)
                    let radius = max(padded.width, padded.height) / 2 + 4
                    presenter?.draw(.circle(center: element.center, radius: radius), label: label ?? (element.label.isEmpty ? nil : nil))
                }

            case .clear:
                presenter?.clearDrawings()

            case .style(let style):
                presenter?.applyStyle(style)

            case .confirm(let message):
                let allowed = await presenter?.confirm(message, seconds: confirmationSeconds) ?? true
                if !allowed { return result(false, "the user said no") }

            case .menu, .place, .mark, .erase, .hold, .watch:
                return result(false, "the session does that itself")

            case .look, .ask, .done:
                break
            }
            return result(true)
        } catch is CancellationError {
            input.releaseAll()
            return result(false, "interrupted")
        } catch {
            input.releaseAll()
            return result(false, error.localizedDescription)
        }
    }

    // MARK: Safety

    func safetyReason(for command: PilotCommand) -> String? {
        let app = PilotWindows.frontApp
        var targetLabel: String?
        switch command {
        case .click(let target, let button, _) where button == .left:
            if let target, case .element(let id) = target {
                targetLabel = scene?.element(id)?.label
            } else if let point = target.flatMap(resolve) ?? Optional(input.currentLocation) {
                targetLabel = PilotAccessibility.elementLabel(at: point)?.label
            }
        default:
            break
        }
        return PilotSafety.reason(for: command, targetLabel: targetLabel, appName: app?.localizedName, bundleID: app?.bundleIdentifier)
    }
}

// MARK: - Safety rules

/// Decides which actions deserve a short pause the user can stop: sending messages, deleting,
/// paying, publishing. Everything else runs without asking, which is what keeps the pilot fast.
enum PilotSafety {
    static let riskyWords: [String] = [
        "send", "send now", "reply all", "delete", "delete forever", "remove", "erase", "empty trash", "move to trash",
        "pay", "pay now", "purchase", "buy", "buy now", "place order", "checkout", "check out", "confirm purchase",
        "subscribe", "transfer", "submit", "publish", "post", "tweet", "share", "merge", "deploy",
        "uninstall", "format", "discard", "don't save", "overwrite", "replace", "sign out", "log out", "unsubscribe",
        "complete order", "confirm payment", "authorize"
    ]

    /// What a button or menu item says when it sends, posts or pays.
    private static let sendingWords = ["send", "send now", "reply all", "post", "publish", "tweet", "submit", "pay", "pay now", "buy", "buy now", "purchase", "place order", "order now",
                                       "confirm purchase", "confirm payment", "complete order", "subscribe", "transfer", "donate", "check out", "checkout"]

    static func sends(_ label: String) -> Bool {
        let label = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // "Send later…" and "Post settings" open something first.
        return sendingWords.contains { label == $0 || label.hasPrefix($0 + " ") && !label.hasSuffix("…") && label.count <= $0.count + 14 }
    }

    static let messagingBundleIDs: Set<String> = [
        "com.apple.MobileSMS", "com.apple.mail", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "com.microsoft.Outlook", "com.microsoft.teams2",
        "com.facebook.archon", "org.whispersystems.signal-desktop", "com.readdle.smartemail-Mac", "com.superhuman.electron",
        "com.linear", "com.figma.Desktop"
    ]

    static func reason(for command: PilotCommand, targetLabel: String?, appName: String?, bundleID: String?) -> String? {
        let inMessaging = bundleID.map { messagingBundleIDs.contains($0) } ?? false
        switch command {
        case .click(_, let button, _):
            guard button == .left, let label = targetLabel?.lowercased(), !label.isEmpty, label.count <= 40 else { return nil }
            for word in riskyWords where matchesWholeWord(word, in: label) {
                return "\(label.capitalizedFirst)…"
            }
            return nil

        case .key(let combo):
            let lower = combo.lowercased().replacingOccurrences(of: " ", with: "")
            let isReturn = lower.hasSuffix("return") || lower.hasSuffix("enter")
            if isReturn, inMessaging {
                return "Sending in \(appName ?? "this app")…"
            }
            if lower.contains("cmd+delete") || lower.contains("cmd+backspace") || lower.contains("command+delete") {
                return bundleID == "com.apple.finder" ? "Moving to Trash…" : "Deleting…"
            }
            if lower.contains("shift+cmd+delete") || lower.contains("cmd+shift+delete") {
                return "Emptying Trash…"
            }
            return nil

        case .menu(let path):
            // Something that still opens a dialog ("Delete…") can be called off there.
            guard let item = path.last?.lowercased(), !item.hasSuffix("…"), !item.hasSuffix("...") else { return nil }
            return riskyWords.contains { $0 != "format" && $0 != "replace" && $0 != "share" && matchesWholeWord($0, in: item) } ? "\(item.capitalizedFirst)…" : nil

        case .type(let text, _):
            if inMessaging, text.hasSuffix("\n") || text.hasSuffix("\r") {
                return "Sending in \(appName ?? "this app")…"
            }
            return nil

        default:
            return nil
        }
    }

    static func matchesWholeWord(_ word: String, in text: String) -> Bool {
        let pattern = "(^|[^a-z])" + NSRegularExpression.escapedPattern(for: word) + "($|[^a-z])"
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}

// MARK: - Apps

enum PilotApps {
    static let searchFolders: [URL] = [
        URL(fileURLWithPath: "/Applications"),
        URL(fileURLWithPath: "/System/Applications"),
        URL(fileURLWithPath: "/System/Applications/Utilities"),
        URL(fileURLWithPath: "/Applications/Utilities"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    ]

    static let aliases: [String: String] = [
        "chrome": "Google Chrome", "vscode": "Visual Studio Code", "vs code": "Visual Studio Code", "code": "Visual Studio Code",
        "settings": "System Settings", "system preferences": "System Settings", "messages": "Messages", "imessage": "Messages",
        "word": "Microsoft Word", "excel": "Microsoft Excel", "powerpoint": "Microsoft PowerPoint", "outlook": "Microsoft Outlook",
        "teams": "Microsoft Teams", "photoshop": "Adobe Photoshop", "terminal": "Terminal", "finder": "Finder", "safari": "Safari"
    ]

    static func applicationURL(named rawName: String) -> URL? {
        let name = aliases[rawName.lowercased()] ?? rawName
        if name.lowercased() == "finder" { return URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app") }
        let target = name.lowercased()
        var best: URL?
        for item in installed() {
            let base = item.deletingPathExtension().lastPathComponent.lowercased()
            if base == target { return item }
            if best == nil, base.hasPrefix(target) || base.hasSuffix(" " + target) { best = item }
        }
        return best
    }

    /// Every app in the app folders, and in the folders inside them: many apps install into a folder of
    /// their own, as /Applications/DaVinci Resolve/DaVinci Resolve.app does. That one was "not
    /// installed", and Skyfall went to download it (19 December 2026).
    static func installed() -> [URL] {
        let fm = FileManager.default
        var apps: [URL] = []
        for folder in searchFolders {
            for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [] {
                if item.pathExtension == "app" { apps.append(item); continue }
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                apps += ((try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []).filter { $0.pathExtension == "app" }
            }
        }
        return apps
    }

    /// Installed apps whose names are close to a misheard one ("Drawer" → Draw).
    static func suggestions(for name: String) -> [String] {
        closest(to: name, among: installed().map { $0.deletingPathExtension().lastPathComponent })
    }

    static func closest(to name: String, among installed: [String]) -> [String] {
        let wanted = name.lowercased().trimmingCharacters(in: .whitespaces)
        guard wanted.count >= 3 else { return [] }
        let scored = Set(installed).compactMap { app -> (app: String, score: Int)? in
            let lower = app.lowercased()
            let distance = editDistance(wanted, lower)
            let sharesStart = lower.count >= 4 && wanted.hasPrefix(lower)
            return sharesStart || distance <= max(1, wanted.count / 4) ? (app, distance) : nil
        }
        return scored.sorted { ($0.score, $0.app) < ($1.score, $1.app) }.prefix(3).map(\.app)
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var previous = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let old = row[j + 1]
                row[j + 1] = a[i] == b[j] ? previous : min(previous, row[j], old) + 1
                previous = old
            }
        }
        return row[b.count]
    }
}

// MARK: - Default apps

/// The user's default browser and mail app, so "open the browser" (or a model that reaches for
/// Safari out of habit) lands in the app they actually use.
enum PilotDefaultApps {
    static let genericBrowserNames: Set<String> = ["browser", "web browser", "the browser", "my browser", "internet", "web", "default browser"]
    static let knownBrowserNames: Set<String> = [
        "safari", "chrome", "google chrome", "firefox", "arc", "edge", "microsoft edge", "brave", "brave browser",
        "opera", "vivaldi", "orion", "zen", "dia", "phi", "phi browser", "chromium"
    ]
    static let genericMailNames: Set<String> = ["mail", "email", "e-mail", "mail app", "email app", "my email", "the mail app", "my mail", "inbox"]

    static var browserURL: URL? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
    }

    static var mailURL: URL? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:someone@example.com")!)
    }

    static func displayName(_ url: URL?) -> String? {
        guard let url else { return nil }
        if let bundle = Bundle(url: url),
           let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String {
            return name
        }
        return url.deletingPathExtension().lastPathComponent
    }

    static var browserName: String? { displayName(browserURL) }
    static var mailName: String? { displayName(mailURL) }

    /// Which app to really open for `name`. Generic names map to the default app, and a
    /// browser the user didn't ask for by name is swapped for their default browser.
    static func isBrowser(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return browserURL.flatMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() } == id
            || ["safari", "chrome", "firefox", "edgemac", "arc", "brave", "opera", "vivaldi", "chromium", "orion", "zen"].contains { id.contains($0) }
    }

    static func resolve(_ name: String, userRequest: String, defaultBrowser: String?, defaultMail: String?) -> String {
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        let request = userRequest.lowercased()
        if let browser = defaultBrowser {
            if genericBrowserNames.contains(lower) { return browser }
            if knownBrowserNames.contains(lower), lower != browser.lowercased(), !mentions(request, lower) {
                return browser
            }
        }
        if let mail = defaultMail, genericMailNames.contains(lower), !mentions(request, "apple mail") {
            return mail
        }
        return name
    }

    private static func mentions(_ text: String, _ name: String) -> Bool {
        PilotSafety.matchesWholeWord(name, in: text)
    }
}

@MainActor
final class PilotWorkspaceActions: PilotSystemActions {
    /// The user's current request, so a browser they named explicitly is respected.
    var userRequest = ""

    func openApplication(named requested: String) async -> String? {
        let name = PilotDefaultApps.resolve(requested, userRequest: userRequest, defaultBrowser: PilotDefaultApps.browserName, defaultMail: PilotDefaultApps.mailName)
        // Already running? Bring it forward without relaunching.
        let lower = (PilotApps.aliases[name.lowercased()] ?? name).lowercased()
        // Even when it's running, ask Launch Services to open it: unlike NSRunningApplication's
        // activate, that reliably brings it to the front from a background app.
        let running = NSWorkspace.shared.runningApplications.first(where: { ($0.localizedName ?? "").lowercased() == lower })
        running?.unhide()
        let defaultURL = name == PilotDefaultApps.browserName ? PilotDefaultApps.browserURL : (name == PilotDefaultApps.mailName ? PilotDefaultApps.mailURL : nil)
        guard let url = running?.bundleURL ?? defaultURL ?? PilotApps.applicationURL(named: name) else { return "No app named “\(name)” is installed." }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }
}
