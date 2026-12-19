import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Records the shortcut that opens and closes Skyfall: click it, press the keys, and it's in use
/// straight away. Esc cancels. While it records, the old shortcut is set aside so pressing it again
/// can be recorded too, and nothing opens.
@MainActor
@Observable
final class ShortcutRecorder {
    private(set) var isRecording = false
    /// The modifiers held down so far, shown while recording.
    private(set) var held: NSEvent.ModifierFlags = []
    /// Why the last shortcut pressed wasn't taken.
    private(set) var problem: String?
    /// What the new shortcut costs other apps, shown under it once it's taken.
    private(set) var note: String?

    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    private var controller: PilotController { .shared }

    func toggle() {
        isRecording ? cancel() : start()
    }

    func start() {
        guard !isRecording else { return }
        problem = nil
        held = []
        isRecording = true
        controller.pauseHotKey()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let taken = MainActor.assumeIsolated {
                guard let self, self.isRecording else { return false }
                self.handle(event)
                return true
            }
            // Taken keys go no further, so ⌘Q or ⌘W is recorded rather than done.
            return taken ? nil : event
        }
        // Switching to another app ends it, as with macOS's own shortcut fields.
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    func cancel() {
        guard isRecording else { return }
        stop()
        controller.registerHotKey()
    }

    /// Back to ⌃⌥Space.
    func reset() {
        if isRecording { stop() }
        use(.default)
    }

    private func stop() {
        isRecording = false
        held = []
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        keyMonitor = nil
        resignObserver = nil
    }

    /// A key going down or a modifier changing, while recording.
    func handle(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.type == .flagsChanged {
            held = flags
            return
        }
        if Int(event.keyCode) == kVK_Escape {
            problem = nil
            return cancel()
        }
        let shortcut = PilotHotKey.Shortcut(keyCode: event.keyCode, flags: flags)
        if let refusal = shortcut.refusal() {
            problem = refusal.message(shortcut.displayString)
            NSSound.beep()
            return
        }
        stop()
        use(shortcut)
    }

    private func use(_ shortcut: PilotHotKey.Shortcut) {
        if controller.changeHotKey(to: shortcut) {
            problem = nil
            note = shortcut.caution
        } else {
            problem = "macOS wouldn't let Skyfall use \(shortcut.displayString). Another app may have it; try another."
            NSSound.beep()
        }
    }
}

/// The shortcut row in Settings: a field that shows the shortcut, and records a new one when clicked.
struct ShortcutRecorderRow: View {
    @State private var recorder: ShortcutRecorder
    @State private var controller = PilotController.shared

    init(recorder: ShortcutRecorder = ShortcutRecorder()) {
        _recorder = State(initialValue: recorder)
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                if controller.settings.hotKey != .default, !recorder.isRecording {
                    Button {
                        recorder.reset()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Reset to \(PilotHotKey.Shortcut.default.displayString)")
                    .accessibilityLabel("Reset shortcut to \(PilotHotKey.Shortcut.default.displayString)")
                }
                field
            }
        } label: {
            Text("Shortcut")
            Text(caption)
                .foregroundStyle(recorder.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
        }
        .onDisappear { recorder.cancel() }
    }

    private var caption: String {
        if let problem = recorder.problem { return problem }
        if recorder.isRecording { return "Press the new keys, with ⌘, ⌃ or ⌥, or a function key. Esc cancels." }
        if let note = recorder.note { return note }
        return "Opens and closes Skyfall from any app. Click to change it."
    }

    private var field: some View {
        Button(action: recorder.toggle) {
            Text(fieldText)
                .font(.system(.body, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(recorder.isRecording && recorder.held.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .frame(minWidth: 112)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(recorder.isRecording ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: recorder.isRecording ? 2 : 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(recorder.isRecording ? "Press Esc to cancel" : "Click, then press a new shortcut")
        .accessibilityLabel(recorder.isRecording ? "Recording shortcut" : "Shortcut \(controller.settings.hotKey.displayString)")
        .accessibilityHint("Click, then press a new shortcut")
    }

    private var fieldText: String {
        guard recorder.isRecording else { return controller.settings.hotKey.displayString }
        let modifiers = PilotHotKey.Shortcut(keyCode: 0, flags: recorder.held).modifiers
        return recorder.held.isEmpty ? "Type Shortcut" : PilotHotKey.Shortcut.modifierSymbols(modifiers) + "…"
    }
}
