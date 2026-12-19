import AppKit
import ApplicationServices
import Foundation

/// Puts things on screen for a trial, reads what became of them, and clears them away. Only ever
/// touches what it put there itself.
@MainActor
final class PilotTrialStager {
    struct Problem: Error { var what: String }

    private let folder: URL
    private let server: PilotTrialServer
    private let port: UInt16
    private var documents: [(name: String, file: URL)] = []
    private var folders: [URL] = []
    private var pages: [String] = []
    /// What the titles of the real pages that are open for this have in them.
    private var sites: [String] = []
    private var windowBefore = CGRect.zero
    /// Where windows are put: clear of the edges, the same every time.
    private let usable: CGRect

    static let editor = "com.apple.TextEdit", notes = "com.apple.Notes"
    /// What the practice note says between tests.
    nonisolated static let practiceNote = "Skyfall practice note\nUsed for testing Skyfall. You can delete it."
    /// The practice note as it was last seen. nil until there is one.
    private var noteText: String?
    /// Whether this trial is about the note.
    private var usesNote = false
    /// Where the user had the Notes window.
    private var notesWindow: CGRect?
    /// Notes shows something that can't be the practice note. Nothing may be typed there.
    private(set) var lostNote = false
    static let pageMark = "· Practice"

    /// Returns once the screen has come to rest, or it has taken long enough.
    private let settled: () async -> Void
    /// Press keys and type as Pilot does.
    private let press: (String) async -> Void, type: (String) async -> Void
    /// Clicks in the middle of the player in front.
    private let clickPlayer: () async -> Void
    private let click: (CGPoint) async -> Void
    /// Whether each statement is true of the player in front, with its controls showing. nil when it can't be told.
    private let playerShows: ([String]) async -> [Bool]?
    /// Notes what's on screen under this name, to see later why a stage couldn't be set.
    private let note: (String) -> Void
    private var message: CFUserNotification?
    var showsMessage: Bool { message != nil }
    /// A video is on, and the private window that was opened.
    private var isPlaying = false, secluded: [PilotTrialEyes.Held] = []
    /// Brings an app's windows in next to the others when Stage Manager has them aside, as Pilot does.
    private let gather: (pid_t, String?) async -> Bool
    /// The words that can be read in the front window, where they are.
    private let read: () async -> [PilotElement]
    /// Where the things a task is about are, found when it was set.
    private var targets: [String: CGRect] = [:], toolbar: [CGRect] = []
    /// The windows in the middle just after a stage with several was set, and what could be read in its pages.
    private var staged: [PilotWindowInfo] = [], wordsBefore: [String: String] = [:]

    init(folder: URL, server: PilotTrialServer, port: UInt16, usable: CGRect, settled: @escaping () async -> Void, press: @escaping (String) async -> Void, type: @escaping (String) async -> Void, click: @escaping (CGPoint) async -> Void, clickPlayer: @escaping () async -> Void, playerShows: @escaping ([String]) async -> [Bool]?, gather: @escaping (pid_t, String?) async -> Bool = { _, _ in false }, read: @escaping () async -> [PilotElement] = { [] }, note: @escaping (String) -> Void = { _ in }) {
        self.settled = settled
        self.gather = gather
        self.read = read
        self.press = press
        self.type = type
        self.click = click
        self.clickPlayer = clickPlayer
        self.playerShows = playerShows
        self.note = note
        self.folder = folder
        self.server = server
        self.port = port
        self.usable = usable
    }

    private static func app(_ bundleID: String) -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first }
    private static var regularApps: [NSRunningApplication] { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular } }

    // MARK: Setting it up

    /// The browser's tabs before this task. Empty when it doesn't tell.
    private(set) var tabsBefore: [String] = []
    /// The windows that were open before this task, by app.
    private var windowsBefore: [pid_t: [PilotTrialEyes.Held]] = [:]

    /// Whether the app's window with this title has come since the task began. Ask it on the main thread
    /// only for other apps: it asks them directly.
    func isNewWindow(_ pid: pid_t, titled title: String) -> Bool {
        guard let before = windowsBefore[pid], !title.isEmpty else { return false }
        // Still loading: any window that has come since is the test's.
        if PilotAccessibility.titleLooksLoading(title) || title == "Untitled" { return PilotTrialEyes.windows(pid).contains { window in !before.contains { $0.isSame(as: window) } } }
        let start = String(title.prefix(20))
        guard let window = PilotTrialEyes.windows(pid).first(where: { PilotTrialEyes.title($0).map { PilotTabs.isSame($0, title) || $0.hasPrefix(start) } ?? false }) else { return false }
        return !before.contains { $0.isSame(as: window) }
    }

    /// Apps whose windows are closed again if they weren't there before.
    private static var tidied: [NSRunningApplication] {
        regularApps.filter { ["com.apple.finder", "com.apple.calculator", "com.apple.systempreferences", "com.apple.iCal", editor].contains($0.bundleIdentifier) || $0.bundleURL == PilotDefaultApps.browserURL }
    }

    func set(_ stage: PilotTrial.Stage, run: String, targets names: [String]) async throws {
        try await set(stage, run: run)
        targets = [:]
        toolbar = []
        guard !names.isEmpty, let pid = PilotWindows.frontApp?.processIdentifier else { return }
        let words = await read()
        for name in names {
            if name == "toolbar" {
                toolbar = await Task.detached { PilotTrialEyes.toolbarButtons(in: pid) }.value
                note("toolbar: \(toolbar.count) buttons")
                continue
            }
            // What the app calls it, or else what's written there.
            let found = await Task.detached { PilotTrialEyes.frames(named: name, in: pid).first }.value
                ?? words.first { $0.label.localizedCaseInsensitiveCompare(name) == .orderedSame }?.frame
                ?? words.first { $0.label.localizedCaseInsensitiveContains(name) }?.frame
            targets[name] = found
            note("“\(name)”: " + (found.map(PilotArranger.corners) ?? "not found"))
        }
    }

    /// The app a real-world task begins in, as the user would have it: nothing is opened in it.
    private func putReal(_ app: String?) async throws {
        let url: URL? = switch app {
        case "browser": PilotDefaultApps.browserURL
        case let id?: NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        case nil: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")
        }
        guard let url else { throw Problem(what: "\(app ?? "Finder") isn't on this Mac") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try await wait(15, for: "\(opened.localizedName ?? "the app") to come forward") { PilotWindows.frontApp?.processIdentifier == opened.processIdentifier }
    }

    func set(_ stage: PilotTrial.Stage, run: String) async throws {
        tabsBefore = await Self.tabs().map(\.title)
        windowsBefore = [:]
        for pid in Self.tidied.map(\.processIdentifier) { windowsBefore[pid] = await Task.detached { PilotTrialEyes.windows(pid) }.value }
        try await put(stage, run: run, index: 0)
        // Let it finish sliding in.
        try await Task.sleep(for: .milliseconds(700))
        // Nobody talks to a page in the second it appears, while the whole Mac is busy with it.
        if !stage.sites.isEmpty { try await Task.sleep(for: .milliseconds(1500)) }
        // "www.example.com wants to know your location" covers what the pictures are compared by.
        if PilotWindows.frontWindowTitle()?.hasSuffix(" wants to") == true { await press("escape"); try await Task.sleep(for: .milliseconds(500)) }
    }

    private func put(_ stage: PilotTrial.Stage, run: String, index: Int) async throws {
        let place = CGRect(x: usable.minX + usable.width * 0.08, y: usable.minY + usable.height * 0.1, width: min(960, usable.width * 0.7), height: usable.height * 0.72)
        switch stage {
        case .message(let title, let text, let button):
            try await put(.page("start"), run: run, index: 0)
            let parts = [kCFUserNotificationAlertHeaderKey: title, kCFUserNotificationAlertMessageKey: text, kCFUserNotificationDefaultButtonTitleKey: button] as CFDictionary
            message = CFUserNotificationCreate(nil, 0, kCFUserNotificationNoteAlertLevel, nil, parts)
            try await wait(6, for: "macOS to show the message") { PilotWindows.systemMessage() != nil }
        case .both(let two):
            try await put(two.behind, run: run, index: 0)
            try await put(two.front, run: run, index: 1)
        case .windows(let parts, let places):
            try await putWindows(parts, in: places, run: run)
        case .document(let name, let text):
            let file = folder.appendingPathComponent("\(run)-\(index)/\(name).rtf")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.document(text).write(to: file)
            documents.append((name, file))
            guard let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.editor) else { throw Problem(what: "TextEdit isn't there") }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let app = try await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: configuration)
            let pid = app.processIdentifier
            let length = (text as NSString).length
            // The first one also has to start TextEdit.
            try await wait(25, for: "the document “\(name)” to open") {
                guard PilotWindows.frontApp?.processIdentifier == pid else { return false }
                return await Task.detached { (PilotTrialEyes.document(pid, name)?.text.count ?? -1) >= min(length, 1) }.value
            }
            await Task.detached {
                if case .success(let window) = PilotArranger.hold(pid, window: name) { _ = PilotArranger.settle(window, in: place) }
                PilotTrialEyes.putCursorAtEnd(pid, name)
            }.value
            windowBefore = await Task.detached { if case .success(let window) = PilotArranger.hold(pid, window: name) { window.frame } else { .zero } }.value
        case .note(let text):
            try await putNote(text, in: place)
        case .real(let app):
            try await putReal(app)
        case .page(let path):
            guard let url = URL(string: "http://127.0.0.1:\(port)/\(path)\(path.contains("?") ? "&" : "?")run=\(run)") else { throw Problem(what: "no such page") }
            pages.append(run)
            guard NSWorkspace.shared.open(url) else { throw Problem(what: "the browser didn't open the page") }
            try await wait(12, for: "the page “\(path)” to open") { !self.server.state(of: run).isEmpty && PilotWindows.frontApp?.bundleURL == PilotDefaultApps.browserURL }
        case .site(let address, let title, .secluded):
            try await openSecluded(address, title)
        case .site(let address, let title, let kind):
            guard let url = URL(string: address) else { throw Problem(what: "no such address") }
            sites.append(title)
            guard NSWorkspace.shared.open(url) else { throw Problem(what: "the browser didn't open \(address)") }
            // Not a tab of the user's that happens to have the same title.
            let before = PilotWindows.frontApp?.bundleURL == PilotDefaultApps.browserURL ? PilotWindows.frontWindowTitle() : nil
            try await Task.sleep(for: .milliseconds(before == nil ? 300 : 900))
            try await wait(25, for: "\(address) to open") { PilotWindows.frontApp?.bundleURL == PilotDefaultApps.browserURL && PilotWindows.frontWindowTitle()?.localizedCaseInsensitiveContains(title) == true }
            // The title is there before the page is.
            await settled()
            if stage.isPlayer {
                isPlaying = true
                guard await play(captions: kind == .captioned) else { throw Problem(what: "the video didn't play with sound") }
            }
        case .folder(let name, let files):
            let place = folder.appendingPathComponent("\(run)-\(index)/\(name)", isDirectory: true)
            for file in files {
                let url = place.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("Nothing much in here.\n".utf8).write(to: url)
            }
            folders.append(place)
            NSWorkspace.shared.open(place)
            try await wait(8, for: "the folder “\(name)” to open") {
                guard let finder = PilotWindows.frontApp, finder.bundleIdentifier == "com.apple.finder" else { return false }
                if PilotWindows.frontWindowTitle() == name { return true }
                // Another Finder window of the user's may have stayed in front.
                let pid = finder.processIdentifier
                _ = await Task.detached { PilotArranger.hold(pid, window: name) }.value
                return false
            }
        }
    }

    // MARK: In the browser

    private static var browser: NSRunningApplication? { PilotDefaultApps.browserURL.flatMap { url in regularApps.first { $0.bundleURL == url } } }

    static func tabs() async -> [PilotTabs.Tab] {
        guard let pid = browser?.processIdentifier else { return [] }
        return await Task.detached { PilotTabs.list(in: pid) }.value
    }

    private func bringBrowserForward() async -> Bool {
        guard let browser = PilotDefaultApps.browserURL else { return false }
        if PilotWindows.frontApp?.bundleURL != browser {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: browser, configuration: configuration)
            // Its window may take a while to slide in, and has no title until then.
            try? await wait(4, for: "the browser") { PilotWindows.frontApp?.bundleURL == browser && PilotWindows.frontWindowTitle()?.isEmpty == false }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return PilotWindows.frontApp?.bundleURL == browser
    }

    /// Closes every tab that `isOurs`, up to `most`, starting with the last. Each one is brought to the
    /// front and checked first.
    func closeTabs(atMost most: Int, where isOurs: ([PilotTabs.Tab]) -> PilotTabs.Tab?) async {
        func isFront(_ tab: PilotTabs.Tab) -> Bool {
            let title = PilotWindows.frontWindowTitle() ?? ""
            return PilotTabs.isSame(title, tab.title) || PilotAccessibility.titleLooksLoading(title) && PilotAccessibility.titleLooksLoading(tab.title)
        }
        var closed = 0, misses = 0
        while closed < most, misses < 3 {
            let now = await Self.tabs()
            guard now.count > 1, let ours = isOurs(now), await bringBrowserForward() else { return }
            if !isFront(ours) || now.filter({ $0.title == ours.title }).count > 1 {
                guard let place = await Self.tabs().last(where: { $0.title == ours.title }), let window = PilotWindows.frontArea(), window.contains(CGPoint(x: place.frame.midX, y: place.frame.midY)) else { return }
                await click(CGPoint(x: place.frame.minX + min(place.frame.width / 2, 70), y: place.frame.midY))
                // One that has been asleep loads again first.
                try? await wait(3, for: "the tab") { isFront(ours) }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard PilotWindows.frontApp?.bundleURL == PilotDefaultApps.browserURL, isFront(ours) else { misses += 1; note("tab “\(ours.title)” didn't come forward: “\(PilotWindows.frontWindowTitle() ?? "")”"); continue }
            await press("cmd+w")
            try? await wait(2, for: "the tab to close") { await Self.tabs().count < now.count }
            if await Self.tabs().count < now.count { closed += 1 } else { misses += 1; note("tab “\(ours.title)” didn't close") }
        }
    }

    /// The last tab that wasn't there before.
    static func newest(of now: [PilotTabs.Tab], since before: [String]) -> PilotTabs.Tab? {
        guard now.count > before.count else { return nil }
        var left = before, new: [PilotTabs.Tab] = []
        for tab in now {
            if let index = left.firstIndex(of: tab.title) { left.remove(at: index) } else { new.append(tab) }
        }
        return new.last ?? now.last
    }

    /// Takes away what runs that were broken off have left behind: their tabs, private windows and
    /// Finder windows. Only started by hand.
    /// Brings back the browser window that was closed last, with its tabs, through the browser's own menu.
    func reopenClosedWindow() async {
        guard let browser = PilotDefaultApps.browserURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        guard let pid = try? await NSWorkspace.shared.openApplication(at: browser, configuration: configuration).processIdentifier else { return }
        try? await wait(5, for: "the browser") { PilotWindows.frontApp?.processIdentifier == pid }
        try? await Task.sleep(for: .milliseconds(800))
        note("browser windows first: " + (await Task.detached { PilotTrialEyes.titles(pid) }.value).joined(separator: " ¦ "))
        let menus = await Task.detached { PilotMenus.listing(PilotMenus.read(pid, within: 1.5, only: "History")) }.value
        note("history menu: " + String(menus.prefix(1200)))
        let chosen = await Task.detached { () -> String in
            for path in [["History", "Reopen Closed Window"], ["History", "Reopen Closed Tab"], ["File", "Reopen Closed Window"], ["File", "Reopen Closed Tab"], ["History", "Reopen Last Closed Window"]] {
                if case .success(let trail) = PilotMenus.locate(path, in: pid), let item = trail.last, PilotMenus.choose(item).ok { return path.joined(separator: " > ") }
            }
            return ""
        }.value
        if chosen.isEmpty { await press("cmd+shift+t") }
        note("reopened with: " + (chosen.isEmpty ? "cmd+shift+t" : chosen))
        try? await Task.sleep(for: .milliseconds(1500))
        note("browser windows now: " + (await Task.detached { PilotTrialEyes.titles(pid) }.value).joined(separator: " ¦ "))
    }

    func tidy(_ titles: [String], windows words: [String] = []) async {
        if let pid = Self.browser?.processIdentifier {
            note("browser windows before: " + (await Task.detached { PilotTrialEyes.titles(pid) }.value).joined(separator: " ¦ "))
            guard words != ["look"] else { return }
            // Never whole windows by what's in their title: a window is called after its tab in front, and the
            // user's own window may be showing one of the test's pages.
            await Task.detached {
                // "window=Title" closes a window with exactly that title, such as an empty one the browser made by itself.
                let exactly = words.filter { $0.hasPrefix("window=") }.map { String($0.dropFirst(7)) }
                for window in PilotTrialEyes.windows(pid) where PilotTrialEyes.title(window).map({ title in title.contains("Incognito") || title.contains("Private") || title == Self.filePicker || exactly.contains(title) }) == true { PilotTrialEyes.close(window) }
            }.value
            try? await Task.sleep(for: .milliseconds(600))
            note("browser windows after: " + (await Task.detached { PilotTrialEyes.titles(pid) }.value).joined(separator: " ¦ "))
        }
        await closeTabs(atMost: 60) { tabs in tabs.last { tab in titles.contains(where: tab.title.localizedCaseInsensitiveContains) } }
        // Finder windows of the test's own folders, and its results folders if asked for by name.
        let folders = Set(PilotTrials.all.flatMap(\.stage.windows) + words.filter { $0.hasPrefix("20") })
        if let pid = Self.app("com.apple.finder")?.processIdentifier {
            await Task.detached { for window in PilotTrialEyes.windows(pid) where PilotTrialEyes.title(window).map(folders.contains) == true { PilotTrialEyes.close(window) } }.value
        }
    }

    /// Gets the video playing with its sound on. A browser may not let a page make sound before someone
    /// has clicked in it, and the player remembers how it was left. Whoever uses this Mac should find
    /// it neither paused nor muted afterwards, and without captions nobody asked for.
    private func play(captions: Bool = false) async -> Bool {
        for turn in 1...4 {
            guard let shows = await playerShows(["The video is playing: the player has a pause button, not a play button", "The video's sound is on: the speaker in the player isn't crossed out",
                                                 "Captions are on: they show over the video, or the captions button in the player has a line under it"]), shows.count == 3 else { return false }
            if shows == [true, true, captions] { return true }
            note("player, look \(turn): \(shows[0] ? "playing" : "paused"), \(shows[1] ? "sound" : "muted"), \(shows[2] ? "captions" : "no captions")")
            if !shows[0] { await clickPlayer() }
            if !shows[1] { await press("m") }
            if shows[2] != captions { await press("c") }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// A private window has none of what the user has saved on a site, and forgets what's done in it.
    private func openSecluded(_ address: String, _ title: String) async throws {
        guard let browser = PilotDefaultApps.browserURL else { throw Problem(what: "no browser") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let pid = try await NSWorkspace.shared.openApplication(at: browser, configuration: configuration).processIdentifier
        try await wait(8, for: "the browser") { PilotWindows.frontApp?.processIdentifier == pid }
        let before = await Task.detached { PilotTrialEyes.windows(pid) }.value
        let opened = await Task.detached {
            for name in ["New Incognito Window", "New Private Window", "New InPrivate Window"] {
                if case .success(let trail) = PilotMenus.locate(["File", name], in: pid), let item = trail.last { return PilotMenus.choose(item).ok }
            }
            return false
        }.value
        guard opened else { throw Problem(what: "this browser has no private windows") }
        var window: PilotTrialEyes.Held?
        try await wait(8, for: "a private window") {
            window = await Task.detached { PilotTrialEyes.windows(pid).first { window in !before.contains { $0.isSame(as: window) } } }.value
            return window != nil
        }
        if let window { secluded.append(window) }
        sites.append(title)
        // A window that has only just opened may miss what's typed into it.
        for attempt in 0..<3 {
            await settled()
            // Now and then the first page of a private window stays blank and takes nothing. The new tab has to
            // go in the private window, never in one of the user's.
            if attempt > 0, let window {
                await Task.detached { PilotTrialEyes.raise(window) }.value
                try await Task.sleep(for: .milliseconds(300))
                guard await Task.detached(operation: { PilotTrialEyes.isMain(window, of: pid) }).value else { throw Problem(what: "the private window didn't come to the front") }
                await press("cmd+t")
                try await Task.sleep(for: .milliseconds(600))
            }
            await press("cmd+l")
            try await Task.sleep(for: .milliseconds(250))
            await type(address)
            try await Task.sleep(for: .milliseconds(250))
            await press("return")
            if (try? await wait(9, for: "", until: { PilotWindows.frontWindowTitle()?.localizedCaseInsensitiveContains(title) == true })) != nil { return await settled() }
            note("private window “\(PilotWindows.frontWindowTitle() ?? "")”")
            // "www.example.com wants to know your location" is in front of the page that did open.
            if PilotWindows.frontWindowTitle()?.hasSuffix(" wants to") == true {
                await press("escape")
                if (try? await wait(3, for: "", until: { PilotWindows.frontWindowTitle()?.localizedCaseInsensitiveContains(title) == true })) != nil { return await settled() }
            }
        }
        throw Problem(what: "\(address) didn't open in a private window")
    }

    // MARK: Several windows

    /// Each in its own window and place, and all of them in the middle together, however Stage Manager
    /// had them.
    private func putWindows(_ parts: [PilotTrial.Stage], in places: [CGRect], run: String) async throws {
        /// What its window's title has in it. Any window of the app for a note.
        func word(_ part: PilotTrial.Stage) -> String {
            switch part { case .site(_, let title, _): title; case .folder(let name, _): name; default: "" }
        }
        var placed: [(pid: pid_t, word: String)] = []
        for (index, part) in parts.enumerated() {
            try await put(part, run: run, index: index + 2)
            try await Task.sleep(for: .milliseconds(400))
            guard let app = PilotWindows.frontApp else { throw Problem(what: "nothing came to the front for \(part.name)") }
            placed.append((app.processIdentifier, word(part)))
        }
        func isIn(_ window: (pid: pid_t, word: String)) -> Bool {
            PilotWindows.list().contains { $0.pid == window.pid && !$0.putAside && (window.word.isEmpty || $0.title.localizedCaseInsensitiveContains(window.word)) }
        }
        note("before bringing them together: " + PilotWindows.list().map { "\($0.app) “\($0.title.prefix(20))”\($0.putAside ? " aside" : "")" }.joined(separator: ", "))
        // Bringing one in can put another aside, or show another that had no room at the edge.
        for _ in 0..<3 {
            for window in placed where !isIn(window) {
                let came = await gather(window.pid, window.word.isEmpty ? nil : window.word)
                note("brought in “\(window.word)”: \(came ? "yes" : "no"); " + PilotWindows.list().map { "\($0.app) “\($0.title.prefix(20))”\($0.putAside ? " aside" : "")" }.joined(separator: ", "))
            }
            if placed.allSatisfy(isIn) { break }
        }
        let missing = placed.filter { !isIn($0) }
        guard missing.isEmpty else { throw Problem(what: "Stage Manager kept these aside: " + missing.map { "“\($0.word)”" }.joined(separator: ", ")) }
        // Only now: Stage Manager moves windows about as it brings them in.
        for (window, share) in zip(placed, places) {
            let area = CGRect(x: usable.minX + usable.width * share.minX, y: usable.minY + usable.height * share.minY, width: usable.width * share.width, height: usable.height * share.height)
            // By a word of its title: what accessibility calls it can differ from what the window list does.
            let moved = await Task.detached { () -> String in
                switch PilotArranger.hold(window.pid, window: window.word.isEmpty ? nil : window.word) {
                case .success(let held): PilotArranger.settle(held, in: area).map { PilotArranger.corners($0) } ?? "didn't move"
                case .failure(let why): why.reason
                }
            }.value
            note("placed “\(window.word)” in \(PilotArranger.corners(area)): \(moved)")
        }
        try await Task.sleep(for: .milliseconds(600))
        staged = PilotWindows.list().filter { !$0.putAside }
        if let pid = Self.browser?.processIdentifier {
            for title in parts.flatMap(\.sites) { wordsBefore[title] = await Task.detached { PilotTrialEyes.words(in: pid, title: title) }.value }
            note("reads in 2048: " + (wordsBefore["2048"] ?? "").replacingOccurrences(of: "\n", with: " ").prefix(400))
        }
    }

    // MARK: The practice note

    private func putNote(_ text: String, in place: CGRect) async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.notes) else { throw Problem(what: "Notes isn't there") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let pid = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration).processIdentifier
        try await wait(15, for: "Notes to open") {
            guard PilotWindows.frontApp?.processIdentifier == pid else { return false }
            return await Task.detached { PilotTrialEyes.note(pid) != nil }.value
        }
        let frame = await Task.detached { if case .success(let window) = PilotArranger.hold(pid, window: nil) { let before = window.frame; _ = PilotArranger.settle(window, in: place); return before } else { return CGRect.zero } }.value
        if notesWindow == nil { notesWindow = frame }
        let open = await Task.detached { PilotTrialEyes.note(pid)?.raw }.value
        // Only ever written in when it's certainly the test's own.
        let isOurs = open.map { $0.isEmpty || $0.hasPrefix("Skyfall practice note") || $0.hasPrefix("Pilot practice note") || $0 == noteText } ?? false
        if !isOurs || lostNote {
            let chosen = await Task.detached { if case .success(let trail) = PilotMenus.locate(["File", "New Note"], in: pid), let item = trail.last { PilotMenus.choose(item).ok } else { false } }.value
            guard chosen else { throw Problem(what: "a new note couldn't be made") }
            try await wait(4, for: "a new note") { await Task.detached { PilotTrialEyes.note(pid)?.raw == "" }.value }
            lostNote = false
        }
        guard await Task.detached(operation: { PilotTrialEyes.fillNote(pid, with: text) }).value else { throw Problem(what: "the practice note couldn't be filled in") }
        noteText = await Task.detached { PilotTrialEyes.note(pid)?.raw }.value
        usesNote = true
        windowBefore = await Task.detached { if case .success(let window) = PilotArranger.hold(pid, window: nil) { window.frame } else { .zero } }.value
    }

    /// Whether `now` can be what became of `before`, one look later.
    nonisolated static func follows(_ before: String, _ now: String) -> Bool {
        if now.isEmpty || now == before { return true }
        guard now.count < before.count + 900 else { return false }
        let lines = before.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 6 }
        // Six letters of a line in a row are enough: it may be what's being changed, or have been read while
        // something was being typed in front of it ("Things tShopping").
        return lines.isEmpty || lines.contains { line in
            let letters = Array(line)
            return (0...(letters.count - 6)).contains { now.contains(String(letters[$0..<($0 + 6)])) }
        }
    }

    /// After the last test: the note says what it's for, and the window is back where it was.
    func leaveNotes() async {
        guard let pid = Self.app(Self.notes)?.processIdentifier, let last = noteText else { return }
        let back = notesWindow
        await Task.detached {
            if let now = PilotTrialEyes.note(pid)?.raw, now == last { _ = PilotTrialEyes.fillNote(pid, with: PilotTrialStager.practiceNote) }
            if let back, !back.isEmpty, case .success(let window) = PilotArranger.hold(pid, window: nil) { _ = PilotArranger.settle(window, in: back) }
        }.value
    }

    private func wait(_ seconds: Double, for what: String, until ready: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try Task.checkCancellation()
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw Problem(what: "couldn't get ready: waited for \(what)")
    }

    /// Rich text, where lines that begin with "• " are a real list, as if typed with the list on.
    static func document(_ text: String) throws -> Data {
        let font = NSFont(name: "Helvetica Neue", size: 16) ?? .systemFont(ofSize: 16)
        let result = NSMutableAttributedString(), list = NSTextList(markerFormat: .disc, options: 0)
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let end = index == lines.count - 1 ? "" : "\n"
            if line.hasPrefix("• ") {
                let style = NSMutableParagraphStyle()
                style.textLists = [list]
                style.tabStops = [NSTextTab(textAlignment: .left, location: 11), NSTextTab(textAlignment: .natural, location: 36)]
                style.headIndent = 36
                result.append(NSAttributedString(string: "\t•\t" + line.dropFirst(2) + end, attributes: [.font: font, .paragraphStyle: style]))
            } else {
                result.append(NSAttributedString(string: line + end, attributes: [.font: font]))
            }
        }
        return try result.data(from: NSRange(location: 0, length: result.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    // MARK: Looking

    func evidence(reading: Bool, said: [String]) async -> PilotTrialEvidence {
        var evidence = PilotTrialEvidence()
        let front = PilotWindows.frontApp
        evidence.front = front?.bundleIdentifier == "com.apple.systempreferences" ? "System Settings" : front?.localizedName ?? ""
        evidence.title = PilotWindows.frontWindowTitle() ?? ""
        evidence.hasMessage = PilotWindows.systemMessage() != nil
        evidence.windows = PilotWindows.list().filter { !$0.putAside }
        evidence.staged = staged
        evidence.targets = targets
        evidence.toolbar = toolbar
        evidence.wordsBefore = wordsBefore
        if !wordsBefore.isEmpty, let pid = Self.browser?.processIdentifier {
            for title in wordsBefore.keys { evidence.wordsIn[title] = await Task.detached(priority: .userInitiated) { PilotTrialEyes.words(in: pid, title: title) }.value }
        }
        evidence.windowBefore = windowBefore
        evidence.usable = usable
        evidence.said = said
        evidence.running = Set(Self.regularApps.compactMap(\.localizedName))
        if let run = pages.last { evidence.page = server.state(of: run) }
        if let document = documents.last, let pid = Self.app(Self.editor)?.processIdentifier {
            let found = await Task.detached(priority: .userInitiated) { PilotTrialEyes.document(pid, document.name) }.value
            // Closed by accident: what was saved is what there is.
            evidence.text = found?.text ?? ((try? NSAttributedString(url: document.file, options: [:], documentAttributes: nil))?.string ?? "")
            evidence.looks = found?.looks ?? []
        }
        if usesNote, let pid = Self.app(Self.notes)?.processIdentifier {
            if let note = await Task.detached(priority: .userInitiated, operation: { PilotTrialEyes.note(pid) }).value {
                if let before = noteText, !Self.follows(before, note.raw) { lostNote = true } else if !lostNote { noteText = note.raw }
                if !lostNote {
                    evidence.text = note.shown
                    evidence.looks = note.looks
                }
            }
        }
        if let place = folders.last { evidence.files = Self.files(in: place) }
        if reading, let pid = front?.processIdentifier {
            evidence.screen = await Task.detached(priority: .userInitiated) { PilotTrialEyes.words(in: pid) }.value
        }
        return evidence
    }

    static func files(in folder: URL) -> [String] {
        let start = folder.resolvingSymlinksInPath().path + "/"
        guard let found = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        return found.compactMap { $0 as? URL }.map { url in
            url.resolvingSymlinksInPath().path.replacingOccurrences(of: start, with: "") + ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? "/" : "")
        }.sorted()
    }

    // MARK: Clearing it away

    /// `press` presses keys as Pilot does. `leaves` is part of the title of a page Pilot ended on.
    /// `launched` are the apps Pilot had to start.
    /// `opened` is how many tabs Pilot opened itself.
    /// The title of the window a page opens to choose a file.
    nonisolated static let filePicker = "Open"

    /// Closes the window for choosing a file, if a page left it open.
    func closePicker(press: (String) async -> Void) async {
        guard let browser = PilotDefaultApps.browserURL, let app = Self.regularApps.first(where: { $0.bundleURL == browser }) else { return }
        let pid = app.processIdentifier
        guard await Task.detached(operation: { PilotTrialEyes.titles(pid).contains(Self.filePicker) }).value else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: browser, configuration: configuration)
        try? await wait(4, for: "the browser") { PilotWindows.frontApp?.processIdentifier == pid && PilotWindows.frontWindowTitle() == Self.filePicker }
        guard PilotWindows.frontApp?.processIdentifier == pid, PilotWindows.frontWindowTitle() == Self.filePicker else { return }
        await press("escape")
        try? await Task.sleep(for: .milliseconds(500))
    }

    func clear(leaves: String?, launched: Set<NSRunningApplication>, opened: Int = 0, press: (String) async -> Void) async {
        if let message { CFUserNotificationCancel(message) }
        message = nil
        if !sites.isEmpty { await closePicker(press: press) }
        for (name, file) in documents {
            guard let pid = Self.app(Self.editor)?.processIdentifier else { continue }
            await Task.detached { PilotTrialEyes.close(pid, window: name, of: file) }.value
        }
        if let pid = Self.app("com.apple.finder")?.processIdentifier {
            for folder in folders { let name = folder.lastPathComponent; await Task.detached { PilotTrialEyes.close(pid, window: name, of: folder) }.value }
        }
        if isPlaying, let title = sites.last, PilotWindows.frontWindowTitle()?.localizedCaseInsensitiveContains(title) == true { _ = await play() }
        isPlaying = false
        // A private window goes as a whole, by its own button. One that Stage Manager has aside may not
        // take that, so it's looked for again, and brought in first.
        for window in secluded.reversed() {
            await Task.detached { PilotTrialEyes.close(window) }.value
            // Its site goes with it. No tab was opened for that one.
            if !sites.isEmpty { sites.removeLast() }
            try? await Task.sleep(for: .milliseconds(400))
        }
        if let pid = Self.browser?.processIdentifier, !secluded.isEmpty {
            let mine = secluded
            for _ in 0..<2 {
                let left = await Task.detached { PilotTrialEyes.windows(pid).filter { window in mine.contains { $0.isSame(as: window) } } }.value
                guard !left.isEmpty else { break }
                note("private windows still open: \(left.count)")
                _ = await gather(pid, nil)
                for window in left { await Task.detached { PilotTrialEyes.close(window) }.value; try? await Task.sleep(for: .milliseconds(300)) }
            }
        }
        secluded = []
        staged = []
        wordsBefore = [:]
        if !tabsBefore.isEmpty {
            let before = tabsBefore
            await closeTabs(atMost: 12) { Self.newest(of: $0, since: before) }
        } else if !pages.isEmpty || !sites.isEmpty {
            // This browser doesn't tell about its tabs. So only when it's certain which one is in front, and
            // never more of them than were opened for this: the user's own tabs are in there too.
            let ours = sites + [Self.pageMark] + (leaves.map { [$0] } ?? [])
            for _ in 0..<(pages.count + sites.count + opened) {
                guard await bringBrowserForward() else { break }
                let title = PilotWindows.frontWindowTitle() ?? ""
                guard ours.contains(where: title.localizedCaseInsensitiveContains) || (opened > 0 && PilotAccessibility.titleLooksLoading(title)) else { break }
                await press("cmd+w")
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        // Any other window that came along, such as a second one of Finder's. One that Stage Manager has
        // aside may not close: it's brought in and closed again.
        for (pid, before) in windowsBefore {
            for turn in 0..<3 {
                let left = await Task.detached { PilotTrialEyes.windows(pid).filter { window in !before.contains(where: { $0.isSame(as: window) }) } }.value
                guard !left.isEmpty else { break }
                if turn > 0 {
                    note("windows still open: \(left.count)")
                    _ = await gather(pid, nil)
                }
                await Task.detached { for window in left { PilotTrialEyes.close(window) } }.value
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        windowsBefore = [:]
        // Apps Pilot opened for this, such as the calculator. Never one the user had open.
        for app in launched where app.bundleIdentifier != Self.editor && app.bundleURL != PilotDefaultApps.browserURL && app != .current {
            app.terminate()
            // Opened again while it's still closing, an app gets stuck in macOS's launcher, and then nobody can
            // open it any more (Calculator, 18 December 2026).
            try? await wait(5, for: "the app to close") { app.isTerminated }
            try? await Task.sleep(for: .milliseconds(1000))
        }
        documents = []; folders = []; pages = []; sites = []
        usesNote = false
        windowBefore = .zero
    }
}

/// Reads and closes windows of other apps through Accessibility. Call it off the main thread.
enum PilotTrialEyes {
    private static func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = copy(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// With `file`, only the window that shows exactly that file: the user may have one with the same name.
    private static func window(_ pid: pid_t, _ title: String, of file: URL? = nil) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return (copy(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).first { window in
            guard (copy(window, kAXTitleAttribute) as? String)?.hasPrefix(title) == true else { return false }
            guard let file, let shown = (copy(window, kAXDocumentAttribute) as? String).flatMap({ URL(string: $0) }) else { return file == nil || copy(window, kAXDocumentAttribute) == nil }
            return shown.resolvingSymlinksInPath().standardizedFileURL.path == file.resolvingSymlinksInPath().standardizedFileURL.path
        }
    }

    private static func first(_ role: String, in element: AXUIElement, depth: Int = 0, deepest: Int = 8) -> AXUIElement? {
        if copy(element, kAXRoleAttribute) as? String == role { return element }
        guard depth < deepest else { return nil }
        for child in copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let found = first(role, in: child, depth: depth + 1, deepest: deepest) { return found } }
        return nil
    }

    static func document(_ pid: pid_t, _ title: String) -> (text: String, looks: [PilotTrialLook])? {
        guard let window = window(pid, title), let area = first(kAXTextAreaRole, in: window), let text = copy(area, kAXValueAttribute) as? String else { return nil }
        var range = CFRange(location: 0, length: (text as NSString).length), value: CFTypeRef?
        var looks: [PilotTrialLook] = []
        if range.length > 0, let whole = AXValueCreate(.cfRange, &range),
           AXUIElementCopyParameterizedAttributeValue(area, kAXAttributedStringForRangeParameterizedAttribute as CFString, whole, &value) == .success, let styled = value as? NSAttributedString {
            styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
                let font = attributes[NSAttributedString.Key("AXFont")] as? [String: Any]
                looks.append(PilotTrialLook(text: (styled.string as NSString).substring(with: range), font: font?["AXFontName"] as? String ?? "", size: (font?["AXFontSize"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return (text, looks)
    }

    /// The note that's open in Notes: its text, the same with the marks of its lists as they look,
    /// and how its parts look. nil when none can be read.
    static func note(_ pid: pid_t) -> (raw: String, shown: String, looks: [PilotTrialLook])? {
        guard let area = noteArea(pid) else { return nil }
        // An empty note has no value at all, but does say that it has no characters.
        guard let raw = copy(area, kAXValueAttribute) as? String ?? ((copy(area, kAXNumberOfCharactersAttribute) as? Int) == 0 ? "" : nil) else { return nil }
        var field = PilotField()
        field.text = raw
        field.selection = NSRange(location: (raw as NSString).length, length: 0)
        field.drawnMarks = PilotFields.drawnMarks(of: area, text: raw, near: 0)
        var shown = "", at = 0
        for start in field.drawnMarks.keys.sorted() where start <= field.end {
            shown += (raw as NSString).substring(with: NSRange(location: at, length: start - at)) + "\t" + field.drawnMarks[start]! + "\t"
            at = start
        }
        shown += (raw as NSString).substring(with: NSRange(location: at, length: max(0, field.end - at)))
        var looks: [PilotTrialLook] = []
        if let styled = PilotFields.styled(area, NSRange(location: 0, length: (raw as NSString).length)) {
            styled.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: styled.length)) { value, range, _ in
                let font = value as? [String: Any]
                looks.append(PilotTrialLook(text: (styled.string as NSString).substring(with: range), font: font?["AXFontName"] as? String ?? "", size: (font?["AXFontSize"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return (raw, shown, looks)
    }

    private static func noteArea(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) else { return nil }
        return first(kAXTextAreaRole, in: window, deepest: 14)
    }

    /// The part of the screen where the note is written.
    static func noteFrame(_ pid: pid_t) -> CGRect? {
        guard let area = noteArea(pid), let frame = PilotAccessibility.frame(of: area) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        return element(app, kAXFocusedWindowAttribute).flatMap { PilotAccessibility.frame(of: $0) }.map { frame.intersection($0) } ?? frame
    }

    /// Replaces the whole note. "• " begins a line of a real list, as in `PilotTrialStager.document`.
    static func fillNote(_ pid: pid_t, with text: String) -> Bool {
        guard let area = noteArea(pid) else { return false }
        func select(_ range: NSRange) {
            var range = CFRange(location: range.location, length: range.length)
            if let value = AXValueCreate(.cfRange, &range) { AXUIElementSetAttributeValue(area, kAXSelectedTextRangeAttribute as CFString, value) }
        }
        func menu(_ name: String) {
            if case .success(let trail) = PilotMenus.locate(["Format", name], in: pid), let item = trail.last, !item.ticked { _ = PilotMenus.choose(item) }
            usleep(60_000)
        }
        AXUIElementSetAttributeValue(area, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let before = copy(area, kAXValueAttribute) as? String ?? ""
        select(NSRange(location: 0, length: (before as NSString).length))
        let lines = text.components(separatedBy: "\n"), plain = lines.map { $0.hasPrefix("• ") ? String($0.dropFirst(2)) : $0 }
        AXUIElementSetAttributeValue(area, kAXSelectedTextAttribute as CFString, plain.joined(separator: "\n") as CFString)
        usleep(80_000)
        if text.isEmpty { return (copy(area, kAXNumberOfCharactersAttribute) as? Int) == 0 }
        let first = (plain[0] as NSString).length + 1, all = (plain.joined(separator: "\n") as NSString).length
        if all > first {
            select(NSRange(location: first, length: all - first))
            menu("Body")
            var at = first, list: NSRange?
            for (index, line) in lines.enumerated().dropFirst() {
                let length = (plain[index] as NSString).length
                if line.hasPrefix("• ") { list = NSRange(location: list?.location ?? at, length: at + length - (list?.location ?? at)) }
                at += length + 1
            }
            if let list { select(list); menu("Bulleted List") }
        }
        select(NSRange(location: all, length: 0))
        usleep(80_000)
        return (copy(area, kAXValueAttribute) as? String)?.hasPrefix(plain.joined(separator: "\n")) == true
    }

    static func putCursorAtEnd(_ pid: pid_t, _ title: String) {
        guard let window = window(pid, title), let area = first(kAXTextAreaRole, in: window), let text = copy(area, kAXValueAttribute) as? String else { return }
        AXUIElementSetAttributeValue(area, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        var range = CFRange(location: (text as NSString).length, length: 0)
        if let end = AXValueCreate(.cfRange, &range) { AXUIElementSetAttributeValue(area, kAXSelectedTextRangeAttribute as CFString, end) }
    }

    /// One particular window, whatever its title becomes.
    struct Held: @unchecked Sendable {
        let element: AXUIElement
        func isSame(as other: Held) -> Bool { CFEqual(element, other.element) }
    }

    static func windows(_ pid: pid_t) -> [Held] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return (copy(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).map(Held.init)
    }

    static func title(_ window: Held) -> String? { copy(window.element, kAXTitleAttribute) as? String }

    /// The front window of an app, as accessibility has it.
    private static func frontWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let place = copy(element, kAXPositionAttribute), let extent = copy(element, kAXSizeAttribute), CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size), size.width > 2, size.height > 2 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Where things in the front window are, by what the app calls them: the same name first, then ones
    /// that have it in their name. Only things the size of a control or an item.
    static func frames(named name: String, in pid: pid_t) -> [CGRect] {
        guard let window = frontWindow(pid) else { return [] }
        var same: [CGRect] = [], partly: [CGRect] = [], left = 2500
        let wanted = name.lowercased()
        func visit(_ element: AXUIElement, _ depth: Int) {
            guard depth < 16, left > 0 else { return }
            left -= 1
            let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute].compactMap { copy(element, $0) as? String }.map { $0.lowercased() }.filter { !$0.isEmpty && $0.count < 80 }
            if !names.isEmpty, let box = frame(element), box.width <= 600, box.height <= 200 {
                if names.contains(wanted) { same.append(box) } else if names.contains(where: { $0.contains(wanted) }) { partly.append(box) }
            }
            for child in copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child, depth + 1) }
        }
        visit(window, 0)
        return (same + partly).sorted { $0.width * $0.height < $1.width * $1.height }
    }

    /// The buttons along the top of the front window.
    static func toolbarButtons(in pid: pid_t) -> [CGRect] {
        guard let window = frontWindow(pid), let bar = first(kAXToolbarRole, in: window, deepest: 4) else { return [] }
        var found: [CGRect] = []
        let controls: Set<String> = [kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXRadioButtonRole]
        func visit(_ element: AXUIElement, _ depth: Int) {
            guard depth < 6 else { return }
            if controls.contains(copy(element, kAXRoleAttribute) as? String ?? ""), let box = frame(element), box.width >= 12, box.width <= 220 { found.append(box); return }
            for child in copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child, depth + 1) }
        }
        visit(bar, 0)
        return found
    }
    static func mainTitle(_ pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        return element(app, kAXMainWindowAttribute).flatMap { copy($0, kAXTitleAttribute) as? String }
    }
    static func titles(_ pid: pid_t) -> [String] { windows(pid).compactMap(title) }

    static func raise(_ window: Held) { AXUIElementPerformAction(window.element, kAXRaiseAction as CFString) }
    static func isMain(_ window: Held, of pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        return element(app, kAXMainWindowAttribute).map { CFEqual($0, window.element) } ?? false
    }

    static func close(_ window: Held) {
        guard let button = element(window.element, kAXCloseButtonAttribute) else { return }
        AXUIElementPerformAction(button, kAXPressAction as CFString)
    }

    /// Closes the window as its red button does. If it asks what to do with changes, they go.
    static func close(_ pid: pid_t, window title: String, of file: URL) {
        guard let window = window(pid, title, of: file), let button = element(window, kAXCloseButtonAttribute) else { return }
        AXUIElementPerformAction(button, kAXPressAction as CFString)
        usleep(250_000)
        guard let still = self.window(pid, title, of: file), let sheet = first(kAXSheetRole, in: still) else { return }
        for child in copy(sheet, kAXChildrenAttribute) as? [AXUIElement] ?? [] where ["Delete", "Don’t Save", "Don't Save", "Revert Changes"].contains(copy(child, kAXTitleAttribute) as? String) {
            AXUIElementPerformAction(child, kAXPressAction as CFString)
            return
        }
    }

    /// Everything that can be read in the front window, or in the one with this in its title.
    static func words(in pid: pid_t, title: String? = nil) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let titled = title.flatMap { title in windows(pid).first { self.title($0)?.localizedCaseInsensitiveContains(title) == true }?.element }
        guard let window = titled ?? (title == nil ? element(app, kAXFocusedWindowAttribute) : nil) else { return "" }
        var found: [String] = [], left = 400
        func read(_ element: AXUIElement, _ depth: Int) {
            guard depth < 12, left > 0 else { return }
            left -= 1
            for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] { if let text = copy(element, name) as? String, !text.isEmpty { found.append(text) } }
            for child in copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { read(child, depth + 1) }
        }
        read(window, 0)
        return found.joined(separator: "\n")
    }
}
