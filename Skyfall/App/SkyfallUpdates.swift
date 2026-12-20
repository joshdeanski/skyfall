import AppKit

/// Checks Skyfall's GitHub releases for a newer version, only when asked from the menu bar.
@MainActor
enum SkyfallUpdates {
    static let latestRelease = URL(string: "https://api.github.com/repos/joshdeanski/skyfall/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/joshdeanski/skyfall/releases")!

    struct Release: Equatable {
        var version: String
        var page: URL
        var download: URL?
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private static var checking = false

    static func check() {
        guard !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let release = try await fetchLatest()
                show(release)
            } catch {
                alert("Couldn't check for updates", "\(error.localizedDescription)\n\nYou can look on the releases page instead.", buttons: ["Open Releases Page", "OK"]) {
                    if $0 == 0 { NSWorkspace.shared.open(releasesPage) }
                }
            }
        }
    }

    static func fetchLatest() async throws -> Release {
        var request = URLRequest(url: latestRelease, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Skyfall/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 { throw UpdateError.noRelease }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw UpdateError.http(http.statusCode) }
        guard let release = parse(data) else { throw UpdateError.unreadable }
        return release
    }

    nonisolated static func parse(_ data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        let dmg = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }
        return Release(version: version(from: tag), page: page, download: (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:)))
    }

    /// "v1.2.0" → "1.2.0".
    nonisolated static func version(from tag: String) -> String {
        var text = tag.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("v") { text.removeFirst() }
        return text
    }

    /// Whether `version` is newer than `current`, number by number ("0.10.0" is newer than "0.9.1").
    nonisolated static func isNewer(_ version: String, than current: String) -> Bool {
        func numbers(_ text: String) -> [Int] {
            text.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let a = numbers(version), b = numbers(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func show(_ release: Release) {
        let current = currentVersion
        guard isNewer(release.version, than: current) else {
            alert("Skyfall is up to date", "You have Skyfall \(current), the newest version.", buttons: ["OK"]) { _ in }
            return
        }
        alert("Skyfall \(release.version) is available", "You have \(current). Skyfall downloads the new version, checks it's signed by its developer and notarized by Apple, puts it in place of this one and opens again.",
              buttons: ["Update", "What's New", "Later"]) {
            switch $0 {
            case 0: SkyfallUpdater.update(to: release)
            case 1: NSWorkspace.shared.open(release.page)
            default: break
            }
        }
    }

    static func alert(_ title: String, _ text: String, buttons: [String], then: (Int) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for button in buttons { alert.addButton(withTitle: button) }
        NSApp.activate()
        let answer = alert.runModal()
        then(answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
    }

    enum UpdateError: LocalizedError {
        case noRelease, http(Int), unreadable

        var errorDescription: String? {
            switch self {
            case .noRelease: "There are no releases yet."
            case .http(let status): "GitHub answered with an error (HTTP \(status))."
            case .unreadable: "GitHub's answer couldn't be read."
            }
        }
    }
}
