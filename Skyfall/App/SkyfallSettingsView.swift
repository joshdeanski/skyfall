import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Skyfall's Settings window, laid out the way System Settings is: a sidebar of sections with
/// coloured icons on the left, and on the right the chosen section's form under the window's own
/// toolbar, which has the section's name and back and forward buttons.
///
/// It's a plain `NavigationSplitView`, so macOS places the window's close, minimise and zoom
/// buttons itself. (They used to be moved by hand to fit a toolbar-less window, and jumped back
/// and forth while the window was resized.)
struct SkyfallSettingsView: View {
    /// The sidebar's width, which can't be dragged: the width the user chose on 19 December 2026.
    static let sidebarWidth: CGFloat = 239
    @Bindable var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(model: model)
                // A sidebar of fixed width that can't be hidden: there are only four sections.
                .navigationSplitViewColumnWidth(min: Self.sidebarWidth, ideal: Self.sidebarWidth, max: Self.sidebarWidth)
                .toolbar(removing: .sidebarToggle)
                .background(SidebarWidthLock(width: Self.sidebarWidth))
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .navigationTitle(model.section.title)
                .toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        Button {
                            model.goBack()
                        } label: {
                            Label("Back", systemImage: "chevron.left")
                        }
                        .help("Back")
                        .disabled(!model.canGoBack)
                        .keyboardShortcut("[", modifiers: .command)

                        Button {
                            model.goForward()
                        } label: {
                            Label("Forward", systemImage: "chevron.right")
                        }
                        .help("Forward")
                        .disabled(!model.canGoForward)
                        .keyboardShortcut("]", modifiers: .command)
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(width: SettingsWindowController.width)
        .frame(minHeight: SettingsWindowController.minimumSize.height, maxHeight: .infinity)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.section {
        case .general: GeneralSettings()
        case .pilot: BehaviourSettings()
        case .voice: VoiceSettingsView()
        case .look: LookSettings()
        }
    }
}

// MARK: - Sidebar

private struct SettingsSidebar: View {
    @Bindable var model: SettingsModel

    var body: some View {
        List(selection: selection) {
            ForEach(SettingsSection.allCases) { section in
                Label {
                    Text(section.title)
                        .lineLimit(1)
                } icon: {
                    SettingsIconTile(section: section)
                }
                .tag(section)
                .accessibilityLabel(section.title)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text("Skyfall \(appVersion)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }
    }

    /// Picking a row goes through the model, so it's remembered for Back and Forward.
    private var selection: Binding<SettingsSection?> {
        Binding(get: { model.section }, set: { if let section = $0 { model.open(section) } })
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}

/// Holds the sidebar at one width, with nothing to drag. SwiftUI's own minimum and maximum widths
/// still let the divider be dragged and the sidebar collapsed, and SwiftUI puts its own limits back
/// on the AppKit split view underneath whenever it updates. So that split view is made a
/// split view with fixed dividers (no resize pointer, and clicks and drags on it do nothing), and it's
/// watched: should the sidebar end up any other width, it's put back at once.
private struct SidebarWidthLock: NSViewRepresentable {
    var width: CGFloat

    final class Probe: NSView {
        var width: CGFloat = 0
        private weak var split: NSSplitView?
        private var observer: NSObjectProtocol?
        private var locking = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopWatching(); return }
            lock()
            DispatchQueue.main.async { [weak self] in self?.lock() }
        }

        private func stopWatching() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            split = nil
        }

        func lock() {
            if split == nil {
                var view: NSView? = superview
                while let current = view, !(current is NSSplitView) { view = current.superview }
                guard let found = view as? NSSplitView else { return }
                split = found
                found.hasFixedDividers = true
                found.window?.invalidateCursorRects(for: found)
                observer = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: found, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.lock() }
                }
            }
            guard let split, !locking else { return }
            locking = true
            defer { locking = false }
            if let sidebar = (split.delegate as? NSSplitViewController)?.splitViewItems.first {
                sidebar.canCollapse = false
                if sidebar.minimumThickness != width { sidebar.minimumThickness = width }
                if sidebar.maximumThickness != width { sidebar.maximumThickness = width }
            }
            if let first = split.arrangedSubviews.first, abs(first.frame.width - width) > 0.5 {
                split.setPosition(width, ofDividerAt: 0)
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.width = width
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.width = width
        nsView.lock()
    }
}

/// Split views whose dividers can't be moved: no resize pointer over them, and clicks and drags on
/// them (which would resize or collapse a pane) do nothing. NSSplitView itself is changed, for the
/// split views marked so: SwiftUI makes its own, keeps it its delegate, and macOS watches it with a
/// subclass of its own, so neither a delegate nor a subclass of ours can be used. Only the divider
/// is affected: the panes inside get their clicks as before.
extension NSSplitView {
    nonisolated(unsafe) private static let fixedKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    var hasFixedDividers: Bool {
        get { (objc_getAssociatedObject(self, Self.fixedKey) as? Bool) ?? false }
        set {
            _ = Self.swapInFixedDividers
            objc_setAssociatedObject(self, Self.fixedKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// Done once: each of NSSplitView's own methods swaps places with the one below that checks first.
    private static let swapInFixedDividers: Void = {
        let pairs: [(Selector, Selector)] = [
            (#selector(NSView.hitTest(_:)), #selector(NSSplitView.skyfall_hitTest(_:))),
            (#selector(NSView.resetCursorRects), #selector(NSSplitView.skyfall_resetCursorRects)),
            (#selector(NSResponder.cursorUpdate(with:)), #selector(NSSplitView.skyfall_cursorUpdate(with:))),
            (#selector(NSResponder.mouseDown(with:)), #selector(NSSplitView.skyfall_mouseDown(with:)))
        ]
        for (original, replacement) in pairs {
            guard let a = class_getInstanceMethod(NSSplitView.self, original),
                  let b = class_getInstanceMethod(NSSplitView.self, replacement) else { continue }
            // Only where NSSplitView has the method itself, so NSView and NSResponder stay as they are.
            if class_addMethod(NSSplitView.self, original, method_getImplementation(b), method_getTypeEncoding(b)) {
                class_replaceMethod(NSSplitView.self, replacement, method_getImplementation(a), method_getTypeEncoding(a))
            } else {
                method_exchangeImplementations(a, b)
            }
        }
    }()

    // After the swap, calling one of these by its own name runs NSSplitView's original.
    @objc private func skyfall_hitTest(_ point: NSPoint) -> NSView? {
        let hit = skyfall_hitTest(point)
        return hasFixedDividers && hit === self ? nil : hit
    }

    @objc private func skyfall_resetCursorRects() {
        if !hasFixedDividers { skyfall_resetCursorRects() }
    }

    @objc private func skyfall_cursorUpdate(with event: NSEvent) {
        if hasFixedDividers { NSCursor.arrow.set() } else { skyfall_cursorUpdate(with: event) }
    }

    @objc private func skyfall_mouseDown(with event: NSEvent) {
        if !hasFixedDividers { skyfall_mouseDown(with: event) }
    }
}

/// A white SF Symbol on a small coloured tile, as System Settings shows its sections.
struct SettingsIconTile: View {
    var section: SettingsSection
    static let size: CGFloat = 22

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Image(systemName: section.symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: Self.size, height: Self.size)
            .background(shape.fill(LinearGradient(colors: Self.colors(section), startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .accessibilityHidden(true)
    }

    /// Graphite, seafoam, ocean and marigold: each a light-to-deep blend of one colour.
    static func colors(_ section: SettingsSection) -> [Color] {
        switch section {
        case .general: [Color(red: 0.58, green: 0.60, blue: 0.64), Color(red: 0.42, green: 0.44, blue: 0.48)]
        case .pilot: [Color(red: 0.22, green: 0.78, blue: 0.66), Color(red: 0.07, green: 0.58, blue: 0.50)]
        case .voice: [Color(red: 0.23, green: 0.55, blue: 0.87), Color(red: 0.10, green: 0.36, blue: 0.70)]
        case .look: [Color(red: 0.98, green: 0.73, blue: 0.27), Color(red: 0.93, green: 0.53, blue: 0.11)]
        }
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @State private var store = SkyfallStore.shared
    @State private var controller = PilotController.shared
    @State private var anthropicKey = ""
    @State private var typeSafeKey = ""
    @State private var typeSafeKeySaved = !PilotSecrets.typeSafeKey.isEmpty
    @State private var launchAtLogin = LaunchAtLogin.isOn
    @State private var permissions = Permissions.now()

    var body: some View {
        Form {
            Section {
                Text("Tell Skyfall what to do, by talking or typing, and watch it use your Mac. Move the mouse to take over at any time; press Esc twice to stop.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                ShortcutRecorderRow()
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in LaunchAtLogin.set(on) }
                LabeledContent("Try it now") {
                    Button {
                        controller.present()
                    } label: {
                        Label("Show Skyfall", systemImage: "cursorarrow.rays")
                    }
                }
            }

            Section {
                Picker("Claude through", selection: binding(\.claudeAccess)) {
                    ForEach(PilotClaudeAccess.allCases) { Text($0.title).tag($0) }
                }
                if controller.settings.claudeAccess == .claudeCode {
                    if PilotClaudeCodeProcess.isInstalled {
                        LabeledContent("Claude Code") {
                            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    } else {
                        LabeledContent("Claude Code") {
                            Label("Not found", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        }
                        Link("Install Claude Code", destination: URL(string: "https://claude.com/claude-code")!)
                            .font(.callout)
                    }
                    Text(PilotClaudeAccess.claudeCode.detail + " It uses your Claude plan's limits. If it says you're not signed in, run `claude` once in Terminal and log in. Skyfall never reads your Claude credentials.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if store.hasAnthropicKey {
                    LabeledContent("Anthropic API key") {
                        HStack {
                            Text("Saved in Keychain").foregroundStyle(.secondary)
                            Button("Remove") { store.saveAnthropicKey("") }
                        }
                    }
                } else {
                    HStack {
                        SecureField("Anthropic API key", text: $anthropicKey)
                        Button("Save") {
                            if store.saveAnthropicKey(anthropicKey) { anthropicKey = "" }
                        }
                        .disabled(anthropicKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Text("Skyfall runs on Claude. Get a key at console.anthropic.com. It's kept in your Keychain and only sent to Anthropic.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Picker("Model", selection: binding(\.claudeModel)) {
                    ForEach(SkyfallModels.all, id: \.id) { Text($0.title).tag($0.id) }
                }
                if typeSafeKeySaved {
                    LabeledContent("TypeSafe API key") {
                        HStack {
                            Text("Saved in Keychain").foregroundStyle(.secondary)
                            Button("Remove") {
                                PilotSecrets.saveTypeSafeKey("")
                                typeSafeKeySaved = false
                            }
                        }
                    }
                } else {
                    HStack {
                        SecureField("TypeSafe API key (optional)", text: $typeSafeKey)
                        Button("Save") {
                            if PilotSecrets.saveTypeSafeKey(typeSafeKey) {
                                typeSafeKey = ""
                                typeSafeKeySaved = true
                                PilotJevClient.warmUp()
                            }
                        }
                        .disabled(typeSafeKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Text("With a TypeSafe key, their quick model Jev does simple things itself (clicks, scrolling, opening apps, pointing things out), finds things on screen by name and checks the work, and Claude does the rest. Skyfall then sends TypeSafe a picture of your front window, what you said and your app names each time you ask for something.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Models")
            }

            Section {
                PermissionRow(title: "Screen Recording", detail: "To see the screen.", allowed: permissions.screen) {
                    PilotScreenCapture.requestPermission()
                    openPane("Privacy_ScreenCapture")
                }
                PermissionRow(title: "Accessibility", detail: "To use the mouse and keyboard, and read buttons and fields.", allowed: permissions.access) {
                    _ = PilotInput.isTrusted(prompt: true)
                    openPane("Privacy_Accessibility")
                }
                PermissionRow(title: "Microphone", detail: "To hear you, only while Skyfall is open.", allowed: permissions.mic) {
                    Task { _ = await PermissionCenter.requestMicrophone(); permissions = .now() }
                }
                PermissionRow(title: "Speech Recognition", detail: "To turn what you say into words, on this Mac.", allowed: permissions.speech) {
                    Task { _ = await PermissionCenter.requestSpeech(); permissions = .now() }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("macOS may ask you to reopen Skyfall after allowing Screen Recording. Typing only? Microphone and Speech Recognition aren't needed.")
            }
        }
        .formStyle(.grouped)
        .onAppear { permissions = .now() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions = .now() }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PilotSettings, Value>) -> Binding<Value> {
        Live.binding(controller, (\PilotController.settings).appending(path: keyPath))
    }
}

// MARK: - Listening and behaviour

private struct BehaviourSettings: View {
    @State private var controller = PilotController.shared
    @State private var languages: [String] = []

    var body: some View {
        Form {
            Section {
                Picker("Listen", selection: binding(\.listening)) {
                    ForEach(PilotListening.allCases) { Text($0.title(shortcut: controller.settings.hotKey.displayString)).tag($0) }
                }
                Picker("Language", selection: binding(\.language)) {
                    Text("Auto").tag("")
                    Divider()
                    ForEach(languages, id: \.self) { Text(PilotLanguage.name($0)).tag($0) }
                    if !controller.settings.language.isEmpty, !languages.contains(controller.settings.language) {
                        Text(PilotLanguage.name(controller.settings.language)).tag(controller.settings.language)
                    }
                }
                .task { languages = await PilotLanguage.choices() }
                Toggle("Type what I say into the text box I'm in", isOn: binding(\.typesWhatISay))
                TextField("Names and words to know", text: binding(\.names), prompt: Text("Your company, people, email addresses"), axis: .vertical)
                    .lineLimit(1...4)
                ParakeetRow()
            } header: {
                Text("Listening")
            } footer: {
                Text("Nothing is turned into words until someone talks, and it all happens on this Mac. Holding the shortcut keeps the mic ready so your first word isn't cut off, but everything is thrown away until you hold the keys. Parakeet (NVIDIA Parakeet TDT 0.6B v3, converted by FluidInference, CC BY 4.0) hears short commands more accurately than Apple's engine, and is used once it's downloaded. Put names and words Skyfall mishears under names and words to know, with commas between; they go to Claude along with what you ask.")
            }

            Section {
                Toggle("Pause before sending, deleting or paying", isOn: binding(\.safetyPauses))
                if controller.settings.safetyPauses {
                    Stepper(value: binding(\.confirmationSeconds), in: 1...10, step: 1) {
                        LabeledContent("Pause length", value: "\(Int(controller.settings.confirmationSeconds)) s")
                    }
                }
            } header: {
                Text("Behaviour")
            } footer: {
                Text("Skyfall ignores speech that matches what your Mac is playing, so videos don't count as instructions. Skyfall uses a cursor of its own: your mouse is hidden while it works and comes back the moment you move it, which also stops Skyfall. Whether replies are read out, and in which voice, is under Voice. Skyfall never types passwords and hands CAPTCHAs back to you.")
            }
        }
        .formStyle(.grouped)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PilotSettings, Value>) -> Binding<Value> {
        Live.binding(controller, (\PilotController.settings).appending(path: keyPath))
    }
}

// MARK: - Look and logs

private struct LookSettings: View {
    @State private var controller = PilotController.shared

    var body: some View {
        Form {
            Section {
                Toggle("Highlight the pointer and its trail", isOn: binding(\.cursorEffects))
                Toggle("Glow around the screen while working", isOn: binding(\.edgeGlow))
                Toggle("Hide the pill during screen recordings", isOn: binding(\.hideFromCaptures))
                    .help("The pill stays on your screen but is left out of screenshots, screen recordings and screen sharing.")
            } header: {
                Text("Look")
            }
            Section {
                Toggle("Show timings for each step", isOn: binding(\.showTimings))
                Button("Show what Skyfall learned about apps") {
                    try? FileManager.default.createDirectory(at: PilotAppNotes.folder, withIntermediateDirectories: true)
                    SkyfallLogs.reveal(PilotAppNotes.folder)
                }
                Button("Forget what Skyfall learned about apps", role: .destructive) { PilotAppNotes.forgetAll() }
            } header: {
                Text("Details")
            } footer: {
                Text("Skyfall keeps short notes on how apps work, to be quicker in them next time. They stay on your Mac.")
            }
            if SkyfallDeveloper.isOn {
                Section {
                    Button("Open the latest session log") { SkyfallLogs.openLatestSession() }
                    Button("Show session logs in Finder") { SkyfallLogs.reveal(SkyfallLogs.sessions) }
                    Button("Show test reports in Finder") { SkyfallLogs.reveal(PilotTrialRunner.folder) }
                } header: {
                    Text("Logs (developer mode)")
                } footer: {
                    Text("Each time Skyfall is open, it keeps a log of what it heard, saw and did in ~/Library/Logs/Skyfall. Screenshots in it are deleted after 7 days. Logs never leave your Mac.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PilotSettings, Value>) -> Binding<Value> {
        Live.binding(controller, (\PilotController.settings).appending(path: keyPath))
    }
}

// MARK: - Pieces

private struct Permissions {
    var screen = false, access = false, mic = false, speech = false

    @MainActor static func now() -> Permissions {
        Permissions(screen: PilotScreenCapture.hasPermission(), access: PilotInput.isTrusted(),
                    mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                    speech: SFSpeechRecognizer.authorizationStatus() == .authorized)
    }
}

private struct PermissionRow: View {
    let title: String, detail: String, allowed: Bool
    let request: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: allowed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(allowed ? .green : .orange)
                .font(.system(size: 16))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if allowed { Text("Allowed").foregroundStyle(.secondary) } else { Button("Allow…", action: request) }
        }
    }
}

private struct ParakeetRow: View {
    private let store = ParakeetModelStore.shared

    var body: some View {
        LabeledContent("More accurate speech") {
            HStack {
                switch store.phase {
                case .absent:
                    Button("Download (461 MB)") { store.download() }
                case .downloading(let fraction):
                    ProgressView(value: fraction).frame(width: 110)
                    Button("Cancel") { store.cancelDownload() }
                case .preparing:
                    ProgressView().controlSize(.small)
                    Text("Getting it ready…").foregroundStyle(.secondary)
                case .installed:
                    Text("Parakeet is on this Mac").foregroundStyle(.secondary)
                    Button("Remove") { store.remove() }
                case .failed(let reason):
                    Text(reason).foregroundStyle(.secondary)
                    Button("Try again") { store.download() }
                }
            }
        }
    }
}

private func openPane(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
}
