import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Skyfall's Settings window: a sidebar of sections on the left, and a grouped form for the one
/// chosen on the right, the way System Settings is laid out.
struct SkyfallSettingsView: View {
    /// Wide enough for "Listening & Behaviour" in full.
    static let sidebarWidth: CGFloat = 232
    @Bindable var model: SettingsModel

    var body: some View {
        // A sidebar of fixed width: it doesn't drag.
        HStack(spacing: 0) {
            SettingsSidebar(model: model)
                .frame(width: Self.sidebarWidth)
                .frame(maxHeight: .infinity)
            Divider()
            detail
                .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
        // macOS 26 blurs the top of each pane's scroll view under the title bar; Settings has nothing there.
        .scrollEdgeEffectHidden(true, for: .top)
        .background(SettingsWindowConfigurator())
        .frame(minWidth: SettingsWindowController.minimumSize.width, minHeight: SettingsWindowController.minimumSize.height)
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
    @State private var hovered: SettingsSection?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(SettingsSection.allCases) { row($0) }
                }
                .padding(.horizontal, 12)
                // Clear of the window's close, minimise and zoom buttons, which sit in the sidebar.
                .padding(.top, 52)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)

            HStack {
                Text("Skyfall \(appVersion)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(SidebarMaterial().ignoresSafeArea())
    }

    private func row(_ section: SettingsSection) -> some View {
        let selected = model.section == section
        let isHovered = hovered == section
        return Button {
            model.section = section
        } label: {
            HStack(spacing: 9) {
                icon(section, selected: selected)
                    .frame(width: 22)
                Text(section.title)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.82))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .background {
                if isHovered && !selected {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.primary.opacity(0.05))
                }
            }
        }
        .buttonStyle(.plain)
        .glassEffect(selected ? .regular : .identity, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onHover { inside in
            hovered = inside ? section : (hovered == section ? nil : hovered)
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Every section shows one of Apple's own SF Symbols, the same size and weight.
    private func icon(_ section: SettingsSection, selected: Bool) -> some View {
        Image(systemName: section.symbol)
            .font(.system(size: 13, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(Color.primary.opacity(selected ? 0.85 : 0.5))
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}

/// The sidebar's see-through backing, macOS's own sidebar material.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Window chrome

/// Gives the window a hidden title and a full-height sidebar, and keeps its buttons where the
/// sidebar expects them, as AppKit puts them back each time the window resizes.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    final class ProbeView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
            DispatchQueue.main.async { [weak self] in self?.configure() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                observers.forEach { NotificationCenter.default.removeObserver($0) }
                observers.removeAll()
            }
        }

        private func configure() {
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
            window.backgroundColor = .windowBackgroundColor
            window.isMovableByWindowBackground = false
            window.toolbar?.isVisible = false
            placeWindowButtons(in: window)
            if observers.isEmpty {
                let names: [Notification.Name] = [
                    NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification,
                    NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification
                ]
                observers = names.map { name in
                    NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.configure() }
                    }
                }
            }
        }

        private func placeWindowButtons(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            let inset: CGFloat = 8, centerFromTop: CGFloat = 28
            for (type, x) in [(NSWindow.ButtonType.closeButton, 9.0), (.miniaturizeButton, 32.0), (.zoomButton, 55.0)] {
                guard let button = window.standardWindowButton(type), let host = button.superview else { continue }
                var frame = button.frame
                frame.origin.x = x + inset
                frame.origin.y = host.bounds.height - centerFromTop - frame.height / 2
                if button.frame != frame { button.frame = frame }
            }
        }
    }

    func makeNSView(context: Context) -> NSView { ProbeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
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
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 52, height: 52)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Skyfall").font(.title3.weight(.semibold))
                        Text("Tell Skyfall what to do, by talking or typing, and watch it use your Mac. Move the mouse to take over at any time; press Esc twice to stop.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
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
                if store.hasAnthropicKey {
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
                Toggle("Use Skyfall's own cursor and hide mine while it works", isOn: binding(\.ownCursor))
            } header: {
                Text("Behaviour")
            } footer: {
                Text("Skyfall ignores speech that matches what your Mac is playing, so videos don't count as instructions. With its own cursor, your mouse is hidden while Skyfall works and comes back the moment you move it, which also stops Skyfall. Whether replies are read out, and in which voice, is under Voice. Skyfall never types passwords and hands CAPTCHAs back to you.")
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
                Button("Open the latest session log") { SkyfallLogs.openLatestSession() }
                Button("Show session logs in Finder") { SkyfallLogs.reveal(SkyfallLogs.sessions) }
                Button("Show test reports in Finder") { SkyfallLogs.reveal(PilotTrialRunner.folder) }
                Button("Show what Skyfall learned about apps") {
                    try? FileManager.default.createDirectory(at: PilotAppNotes.folder, withIntermediateDirectories: true)
                    SkyfallLogs.reveal(PilotAppNotes.folder)
                }
                Button("Forget what Skyfall learned about apps", role: .destructive) { PilotAppNotes.forgetAll() }
            } header: {
                Text("Logs")
            } footer: {
                Text("Each time Skyfall is open, it keeps a log of what it heard, saw and did in ~/Library/Logs/Skyfall. Screenshots in it are deleted after 7 days. Logs never leave your Mac.")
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
