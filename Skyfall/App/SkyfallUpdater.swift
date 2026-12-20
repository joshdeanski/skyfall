import AppKit
import Security

/// Updates Skyfall in place: downloads the release's disk image, checks the app in it is Skyfall,
/// newer, signed by the same developer as this copy and notarized by Apple, puts it where this copy
/// is and opens it again. Anything it can't do, it says, and offers the disk image instead.
@MainActor
enum SkyfallUpdater {
    private static var updating: Task<Void, Never>?
    private static var panel: SkyfallUpdatePanel?

    static func update(to release: SkyfallUpdates.Release) {
        if updating != nil {
            panel?.show()
            return
        }
        guard let download = release.download else { return offerDownload(release, why: Failure.noDiskImage.localizedDescription) }
        let app = Bundle.main.bundleURL
        if let why = whyNotInPlace(app) { return offerDownload(release, why: why) }
        guard let team = runningTeam(), let bundleID = Bundle.main.bundleIdentifier else {
            return offerDownload(release, why: Failure.unsignedHere.localizedDescription)
        }
        let expected = Expected(bundleID: bundleID, team: team, newerThan: SkyfallUpdates.currentVersion)
        let panel = SkyfallUpdatePanel(title: "Updating Skyfall to \(release.version)") { cancel() }
        self.panel = panel
        panel.show()
        updating = Task {
            defer {
                updating = nil
                self.panel = nil
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Skyfall update \(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            do {
                panel.say("Downloading…", progress: 0)
                let dmg = try await SkyfallDownload.file(from: download, into: folder) { fraction in
                    Task { @MainActor in panel.say("Downloading…", progress: fraction) }
                }
                try Task.checkCancellation()
                panel.say("Checking it's signed and notarized…", progress: nil)
                let writable = FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
                    && FileManager.default.isWritableFile(atPath: app.path)
                let stagingFolder = writable ? app.deletingLastPathComponent() : folder
                let staged = try await Task.detached(priority: .userInitiated) {
                    try prepare(dmg, in: folder, stagingIn: stagingFolder, expected: expected)
                }.value
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: staged)
                    throw CancellationError()
                }
                panel.say("Installing…", progress: nil)
                panel.cantCancel()
                if writable {
                    try await Task.detached(priority: .userInitiated) { try install(staged, over: app) }.value
                } else {
                    try installAsAdministrator(staged, over: app)
                }
                panel.say("Opening Skyfall \(release.version)…", progress: nil)
                relaunch(app)
            } catch is CancellationError {
                panel.close()
            } catch let error as URLError where error.code == .cancelled {
                panel.close()
            } catch {
                panel.close()
                offerDownload(release, why: error.localizedDescription)
            }
        }
    }

    static func cancel() {
        updating?.cancel()
    }

    // MARK: Checks

    /// What the new app must be.
    struct Expected: Sendable {
        var bundleID: String
        var team: String
        var newerThan: String
    }

    enum Failure: LocalizedError, Equatable {
        case noDiskImage, unsignedHere, download(Int), notMounted(String), noApp, notSkyfall(String)
        case notNewer(String), notTrusted(String), notReplaced(String), tool(String)

        var errorDescription: String? {
            switch self {
            case .noDiskImage: "The release has no disk image."
            case .unsignedHere: "This copy of Skyfall isn't signed with a Developer ID, so there's no signature to match the new one against."
            case .download(let status): "The download failed (HTTP \(status))."
            case .notMounted(let why): "The disk image couldn't be opened: \(why)"
            case .noApp: "There's no app in the disk image."
            case .notSkyfall(let id): "The app in the disk image isn't Skyfall (\(id))."
            case .notNewer(let version): "The app in the disk image is version \(version), which isn't newer than this one."
            case .notTrusted(let why): "The new app isn't signed by Skyfall's developer and notarized by Apple: \(why)"
            case .notReplaced(let why): "The new app couldn't be put in place: \(why)"
            case .tool(let why): why
            }
        }
    }

    /// Why this copy can't be replaced where it is, or nil when it can.
    static func whyNotInPlace(_ app: URL) -> String? {
        if app.path.contains("/AppTranslocation/") {
            return "Skyfall is running from a temporary place macOS made for it. Move it into Applications and open it from there."
        }
        if (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
            return "Skyfall is running from its disk image. Drag it into Applications and open it from there."
        }
        return nil
    }

    /// The team that signed this running copy.
    private static func runningTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return team(of: staticCode)
    }

    nonisolated static func team(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return team(of: code)
    }

    nonisolated private static func team(of code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Throws unless `app` is the expected app, newer, signed by the same team and notarized: the
    /// whole of it, every architecture and everything nested in it.
    nonisolated static func check(_ app: URL, expected: Expected) throws {
        let info = Bundle(url: app)?.infoDictionary ?? [:]
        let id = info["CFBundleIdentifier"] as? String ?? "no identifier"
        guard id == expected.bundleID else { throw Failure.notSkyfall(id) }
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        guard SkyfallUpdates.isNewer(version, than: expected.newerThan) else { throw Failure.notNewer(version) }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw Failure.notTrusted("it isn't signed.") }
        let text = "identifier \"\(expected.bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(expected.team)\" and notarized"
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { throw Failure.notTrusted("the check couldn't be set up.") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw Failure.notTrusted((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status).")
        }
    }

    // MARK: Disk image

    /// Opens the disk image, copies the app in it into `stagingFolder` under a hidden name, checks
    /// the copy, and closes the disk image. The checked copy is what gets installed.
    nonisolated static func prepare(_ dmg: URL, in folder: URL, stagingIn stagingFolder: URL, expected: Expected) throws -> URL {
        let mountPoint = folder.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let attached: Data
        do {
            attached = try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noautoopen", "-readonly", "-mountpoint", mountPoint.path, "-plist"])
        } catch {
            throw Failure.notMounted(error.localizedDescription)
        }
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"]) }
        guard mountPoints(fromAttach: attached).contains(where: { URL(fileURLWithPath: $0).standardizedFileURL == mountPoint.standardizedFileURL }) else {
            throw Failure.notMounted("it didn't open where expected.")
        }
        let apps = (try? FileManager.default.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "app" } ?? []
        guard let found = apps.first(where: { Bundle(url: $0)?.bundleIdentifier == expected.bundleID }) ?? apps.first else { throw Failure.noApp }
        let staged = stagingFolder.appendingPathComponent(".Skyfall-update-\(UUID().uuidString.prefix(8)).app")
        do {
            _ = try run("/usr/bin/ditto", [found.path, staged.path])
            try check(staged, expected: expected)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return staged
    }

    /// The places `hdiutil attach -plist` opened the disk image at.
    nonisolated static func mountPoints(fromAttach plist: Data) -> [String] {
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else { return [] }
        return entities.compactMap { $0["mount-point"] as? String }
    }

    // MARK: Installing

    /// Puts `staged` where `app` is: the old copy is moved aside, the new one moved in, and the old
    /// one deleted. If the new one can't be moved in, the old one goes back.
    nonisolated static func install(_ staged: URL, over app: URL) throws {
        let files = FileManager.default
        let old = app.deletingLastPathComponent().appendingPathComponent(".Skyfall-old-\(UUID().uuidString.prefix(8)).app")
        do {
            try files.moveItem(at: app, to: old)
        } catch {
            try? files.removeItem(at: staged)
            throw Failure.notReplaced(error.localizedDescription)
        }
        do {
            try files.moveItem(at: staged, to: app)
        } catch {
            try? files.moveItem(at: old, to: app)
            try? files.removeItem(at: staged)
            throw Failure.notReplaced(error.localizedDescription)
        }
        try? files.removeItem(at: old)
    }

    /// The same, for a copy in a folder only an administrator can change: macOS asks for the password.
    private static func installAsAdministrator(_ staged: URL, over app: URL) throws {
        let folder = app.deletingLastPathComponent()
        let new = folder.appendingPathComponent(".Skyfall-update-\(UUID().uuidString.prefix(8)).app")
        let old = folder.appendingPathComponent(".Skyfall-old-\(UUID().uuidString.prefix(8)).app")
        let q = shellQuoted
        let command = "/usr/bin/ditto \(q(staged.path)) \(q(new.path)) && /bin/mv \(q(app.path)) \(q(old.path)) && "
            + "{ /bin/mv \(q(new.path)) \(q(app.path)) || { /bin/mv \(q(old.path)) \(q(app.path)); /bin/rm -rf \(q(new.path)); exit 1; }; } && /bin/rm -rf \(q(old.path))"
        let source = "do shell script \"\(appleScriptQuoted(command))\" with prompt \"Skyfall wants to replace itself with the new version.\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        try? FileManager.default.removeItem(at: staged)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -128 { throw CancellationError() }
            throw Failure.notReplaced(error[NSAppleScript.errorMessage] as? String ?? "it wasn't allowed.")
        }
    }

    nonisolated static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    nonisolated static func appleScriptQuoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Opens the new copy once this one has quit, and quits.
    private static func relaunch(_ app: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? process.run()
        NSApp.terminate(nil)
    }

    // MARK: Running tools

    nonisolated static func run(_ tool: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Both read at once, so a full pipe never holds the tool up.
        final class Said: @unchecked Sendable { var data = Data() }
        let said = Said()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global().async {
            said.data = errors.fileHandleForReading.readDataToEndOfFile()
            reading.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: said.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.tool(message.isEmpty ? "\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(process.terminationStatus))." : message)
        }
        return data
    }

    // MARK: Telling the user

    private static func offerDownload(_ release: SkyfallUpdates.Release, why: String) {
        SkyfallUpdates.alert("Couldn't update Skyfall", "\(why)\n\nYou can download the disk image, open it and drag Skyfall into Applications instead.",
                             buttons: ["Download", "OK"]) {
            if $0 == 0 { NSWorkspace.shared.open(release.download ?? release.page) }
        }
    }
}

/// A download into a folder of Skyfall's own, with its progress.
enum SkyfallDownload {
    static func file(from url: URL, into folder: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let watcher = Watcher(progress)
        let (temporary, response) = try await URLSession.shared.download(from: url, delegate: watcher)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temporary)
            throw SkyfallUpdater.Failure.download(http.statusCode)
        }
        let file = folder.appendingPathComponent(url.lastPathComponent.isEmpty ? "Skyfall.dmg" : url.lastPathComponent)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
        return file
    }

    private final class Watcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: @Sendable (Double) -> Void
        var observation: NSKeyValueObservation?

        init(_ progress: @escaping @Sendable (Double) -> Void) {
            self.progress = progress
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let progress = self.progress
            observation = task.progress.observe(\.fractionCompleted) { watched, _ in progress(watched.fractionCompleted) }
        }
    }
}

/// A small window that shows how the update is going, with Cancel until it's being installed.
@MainActor
final class SkyfallUpdatePanel {
    private let window: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let button: NSButton
    private let target: ButtonTarget

    init(title: String, onCancel: @escaping @MainActor () -> Void) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 112), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.level = .floating
        target = ButtonTarget(onCancel)
        button = NSButton(title: "Cancel", target: target, action: #selector(ButtonTarget.pressed))
        button.keyEquivalent = "\u{1b}"
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        let stack = NSStackView(views: [label, bar, button])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40)
        ])
        button.setContentHuggingPriority(.required, for: .horizontal)
        stack.setCustomSpacing(14, after: bar)
        window.contentView = content
    }

    func show() {
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// `progress` from 0 to 1, or nil while it can't be told.
    func say(_ text: String, progress: Double?) {
        label.stringValue = text
        if let progress {
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
            bar.doubleValue = progress
        } else {
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        }
    }

    func cantCancel() {
        button.isEnabled = false
    }

    func close() {
        window.close()
    }

    @MainActor
    private final class ButtonTarget: NSObject {
        let action: @MainActor () -> Void

        init(_ action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @objc func pressed() {
            action()
        }
    }
}
