import AppKit
import AVFoundation
import Speech

/// Skyfall's menu in the menu bar: everything it can do, without opening a window.
@MainActor
final class SkyfallMenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let store: SkyfallStore
    private let settings: SettingsWindowController
    private var controller: PilotController { .shared }

    init(store: SkyfallStore, settings: SettingsWindowController) {
        self.store = store
        self.settings = settings
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.toolTip = "Skyfall"
        updateIcon()
        watch()
    }

    // MARK: The icon

    /// The icon follows what Skyfall is doing: closed, open, working, or waiting on purpose.
    private func watch() {
        withObservationTracking {
            _ = controller.phase
            _ = controller.isPresented
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateIcon()
                self?.watch()
            }
        }
    }

    private func updateIcon() {
        let image: NSImage?
        switch controller.phase {
        case .acting, .thinking where controller.isRunning:
            image = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "Skyfall is working")
        case .waiting:
            image = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Skyfall is waiting")
        default:
            image = SkyfallGlyph.image(open: controller.isPresented)
        }
        image?.isTemplate = true
        item.button?.image = image
    }

    // MARK: The menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = controller.settings
        let shortcut = settings.hotKey.displayString

        menu.addItem(header("Skyfall · \(status)"))
        if !store.hasAnthropicKey, settings.claudeAccess == .apiKey {
            menu.addItem(action("Add Your Anthropic Key…", symbol: "key.fill") { [weak self] in self?.store.openSettings(section: .general) })
        }
        menu.addItem(.separator())

        menu.addItem(action(controller.isPresented ? "Hide Skyfall" : "Show Skyfall", symbol: "cursorarrow.rays", key: shortcut) { [weak self] in
            self?.controller.toggle()
        })
        menu.addItem(action("Type a Request…", symbol: "keyboard") { [weak self] in
            guard let self else { return }
            if !self.controller.isPresented { self.controller.present() }
            self.controller.showsTextField = true
        })
        let stop = action("Stop", symbol: "stop.circle") { [weak self] in
            self?.controller.stopTest()
            self?.controller.stop(cause: "the menu bar")
        }
        stop.isEnabled = controller.isRunning
        menu.addItem(stop)
        let clear = action("Clear Drawings", symbol: "pencil.and.scribble") { [weak self] in self?.controller.clearDrawings() }
        clear.isEnabled = !controller.overlay.drawings.isEmpty
        menu.addItem(clear)
        menu.addItem(.separator())

        menu.addItem(submenu("Listen", symbol: "waveform", PilotListening.allCases.map { listening in
            choice(listening.title(shortcut: shortcut), on: settings.listening == listening) { [weak self] in
                self?.controller.settings.listening = listening
            }
        }))
        menu.addItem(submenu("Model", symbol: "sparkles", SkyfallModels.all.map { model in
            choice(model.title, on: settings.claudeModel == model.id) { [weak self] in
                self?.controller.settings.claudeModel = model.id
            }
        }))
        menu.addItem(submenu("Options", symbol: "slider.horizontal.3", [
            toggle("Pause Before Sending, Deleting or Paying", \.safetyPauses),
            toggle("Speak Replies Out Loud", \.speakReplies),
            .separator(),
            toggle("Highlight the Pointer and Its Trail", \.cursorEffects),
            toggle("Glow Around the Screen While Working", \.edgeGlow),
            toggle("Hide the Pill in Screen Recordings", \.hideFromCaptures),
            toggle("Show Timings for Each Step", \.showTimings)
        ]))
        menu.addItem(permissionsMenu())
        menu.addItem(.separator())

        if SkyfallDeveloper.isOn {
            menu.addItem(submenu("Logs", symbol: "doc.text.magnifyingglass", [
                action("Open the Latest Session Log") { SkyfallLogs.openLatestSession() },
                action("Show Session Logs in Finder") { SkyfallLogs.reveal(SkyfallLogs.sessions) },
                action("Show Test Reports in Finder") { SkyfallLogs.reveal(PilotTrialRunner.folder) }
            ]))
            menu.addItem(submenu("Test Skyfall", symbol: "checklist", [
                note("These take over the screen. Move the mouse to stop."),
                action("Quick Test (about 12 minutes)") { [weak self] in self?.controller.runTest(.init(which: .quick)) },
                action("Everything (about 30 minutes)") { [weak self] in self?.controller.runTest(.init(which: .all)) },
                action("Rehearse Without a Model") { [weak self] in self?.controller.runTest(.init(which: .rehearsal(""))) }
            ]))
            menu.addItem(.separator())
        }
        menu.addItem(action("Settings…", symbol: "gearshape", key: "⌘,") { [weak self] in self?.store.openSettings(section: .general) })
        let login = action("Open at Login") { LaunchAtLogin.set(!LaunchAtLogin.isOn) }
        login.state = LaunchAtLogin.isOn ? .on : .off
        menu.addItem(login)
        menu.addItem(action("Check for Updates…", symbol: "arrow.down.circle") { SkyfallUpdates.check() })
        menu.addItem(action("About Skyfall") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        })
        menu.addItem(action("Quit Skyfall", key: "⌘Q") { NSApp.terminate(nil) })
    }

    private var status: String {
        if controller.isRunning { return controller.phase == .waiting ? "Waiting" : "Working" }
        if controller.isPresented { return controller.isListening ? "Listening" : "Open" }
        return "Standby"
    }

    private func permissionsMenu() -> NSMenuItem {
        let screen = PilotScreenCapture.hasPermission(), access = PilotInput.isTrusted()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        let allGood = screen && access && mic && speech
        let rows: [NSMenuItem] = [
            permission("Screen Recording", allowed: screen, pane: "Privacy_ScreenCapture") { PilotScreenCapture.requestPermission() },
            permission("Accessibility", allowed: access, pane: "Privacy_Accessibility") { _ = PilotInput.isTrusted(prompt: true) },
            permission("Microphone", allowed: mic, pane: "Privacy_Microphone") { Task { _ = await PermissionCenter.requestMicrophone() } },
            permission("Speech Recognition", allowed: speech, pane: "Privacy_SpeechRecognition") { Task { _ = await PermissionCenter.requestSpeech() } }
        ]
        return submenu(allGood ? "Permissions" : "Permissions Needed", symbol: allGood ? "lock.shield" : "exclamationmark.triangle", rows)
    }

    private func permission(_ name: String, allowed: Bool, pane: String, ask: @escaping () -> Void) -> NSMenuItem {
        let row = action(allowed ? "\(name): Allowed" : "\(name): Allow…") {
            ask()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
        }
        row.image = NSImage(systemSymbolName: allowed ? "checkmark.circle.fill" : "exclamationmark.circle", accessibilityDescription: nil)
        return row
    }

    // MARK: Building items

    private func header(_ title: String) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.isEnabled = false
        return row
    }

    private func note(_ title: String) -> NSMenuItem {
        let row = header(title)
        row.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        return row
    }

    private func action(_ title: String, symbol: String? = nil, key: String? = nil, _ run: @escaping () -> Void) -> NSMenuItem {
        let row = ClosureMenuItem(title: title, run: run)
        if let symbol { row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        // Shortcuts are only shown: the real ones are global (the hot key) or the app's own.
        if let key, !key.isEmpty {
            row.attributedTitle = NSAttributedString(string: title)
            row.toolTip = key
            let tab = NSMutableAttributedString(string: title + "\t")
            tab.append(NSAttributedString(string: key, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
            let style = NSMutableParagraphStyle()
            style.tabStops = [NSTextTab(textAlignment: .right, location: 300)]
            tab.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: tab.length))
            row.attributedTitle = tab
        }
        return row
    }

    private func choice(_ title: String, on: Bool, _ run: @escaping () -> Void) -> NSMenuItem {
        let row = ClosureMenuItem(title: title, run: run)
        row.state = on ? .on : .off
        return row
    }

    private func toggle(_ title: String, _ path: WritableKeyPath<PilotSettings, Bool>) -> NSMenuItem {
        choice(title, on: controller.settings[keyPath: path]) { [weak self] in
            guard let self else { return }
            self.controller.settings[keyPath: path].toggle()
        }
    }

    private func submenu(_ title: String, symbol: String, _ rows: [NSMenuItem]) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        rows.forEach(menu.addItem)
        row.submenu = menu
        return row
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}

/// The Claude models Skyfall offers.
enum SkyfallModels {
    struct Model { let id: String, title: String }
    static let all = [
        Model(id: "claude-haiku-5-5", title: "Haiku 5.5 (fastest, cheapest)"),
        Model(id: "claude-sonnet-5-5", title: "Sonnet 5.5 (recommended)"),
        Model(id: "claude-sonnet-5-6", title: "Sonnet 5.6"),
        Model(id: "claude-opus-5-5", title: "Opus 5.5"),
        Model(id: "claude-opus-5-6", title: "Opus 5.6 (smartest)")
    ]
}

/// Developer mode: logs, test reports and the test runs, for working on Skyfall itself. Off for
/// everyone else, so nothing they say or see is written down. Only what Skyfall learns about apps
/// (`PilotAppNotes`) is kept either way. Turn it on with
/// `defaults write io.github.joshdeanski.skyfall developerMode -bool YES` and reopen Skyfall;
/// `Scripts/test-skyfall.sh` turns it on for its own runs (`-pilotTest`).
enum SkyfallDeveloper {
    static let defaultsKey = "developerMode"

    nonisolated static var isOn: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey) || ProcessInfo.processInfo.arguments.contains("-pilotTest")
    }
}

/// Where Skyfall writes its logs, in developer mode only.
enum SkyfallLogs {
    static var sessions: URL { PilotSessionLog.folder }

    static func reveal(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    static func openLatestSession() {
        let files = (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let latest = files.filter { $0.pathExtension == "txt" }.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        if let latest { NSWorkspace.shared.open(latest) } else { reveal(sessions) }
    }
}

/// The menu bar icon: a little parachute carrying a pointer. Drawn in code, so it stays sharp.
enum SkyfallGlyph {
    static func image(open: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            // The canopy.
            let canopy = NSBezierPath()
            canopy.move(to: NSPoint(x: 2, y: 8))
            canopy.curve(to: NSPoint(x: 16, y: 8), controlPoint1: NSPoint(x: 2.5, y: 0.5), controlPoint2: NSPoint(x: 15.5, y: 0.5))
            canopy.curve(to: NSPoint(x: 9, y: 7.2), controlPoint1: NSPoint(x: 13.6, y: 6.6), controlPoint2: NSPoint(x: 11.4, y: 6.6))
            canopy.curve(to: NSPoint(x: 2, y: 8), controlPoint1: NSPoint(x: 6.6, y: 6.6), controlPoint2: NSPoint(x: 4.4, y: 6.6))
            canopy.close()
            if open { canopy.fill() } else { canopy.lineWidth = 1.3; canopy.stroke() }
            // The lines.
            let lines = NSBezierPath()
            lines.lineWidth = 0.9
            for x in [2.6, 9.0, 15.4] {
                lines.move(to: NSPoint(x: x, y: 8))
                lines.line(to: NSPoint(x: 9, y: 11.6))
            }
            lines.stroke()
            // The pointer it carries.
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 7.6, y: 11.2))
            arrow.line(to: NSPoint(x: 7.6, y: 17.6))
            arrow.line(to: NSPoint(x: 9.2, y: 16.1))
            arrow.line(to: NSPoint(x: 10.4, y: 18.2))
            arrow.line(to: NSPoint(x: 11.3, y: 17.7))
            arrow.line(to: NSPoint(x: 10.2, y: 15.6))
            arrow.line(to: NSPoint(x: 12.3, y: 15.5))
            arrow.close()
            arrow.fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
