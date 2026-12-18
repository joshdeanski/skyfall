import AppKit
import SwiftUI

/// The floating panel that holds the capsule, pinned top-centre under the menu bar. It can take
/// keyboard focus without activating Skyfall, so the app you're working in stays in front.
final class PilotCapsuleWindow: NSPanel {
    static let size = CGSize(width: 560, height: 230)

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Giving the keyboard back orders the panel out and in again (`releaseKeyboard`). With
        // AppKit's own window animation that showed as the pill closing and opening again.
        animationBehavior = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // Dragging is the pill's own gesture. Letting AppKit move the window from anywhere made
        // the typing box shift under a held click.
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isFloatingPanel = true
        worksWhenModal = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Capsule

/// A small Liquid Glass pill. In Standby it's only the mic and keyboard; otherwise it says Listening,
/// Working, Waiting or Dictating on the left. The keyboard button stretches the same pill into a
/// box to type in, and it shrinks back as soon as you send or leave it. Drag the pill to move it.
struct PilotCapsuleView: View {
    @Bindable var controller: PilotController
    @FocusState private var fieldFocused: Bool
    @State private var statusWidth: CGFloat = 61
    @State private var pillFrame: CGRect = .zero
    @State private var clickMonitor: Any?

    var body: some View {
        let low = controller.capsuleSitsLow
        VStack(spacing: 0) {
            if low { Spacer(minLength: 0) }
            // Sitting low (at the bottom of the screen) the countdown and hints go above the pill,
            // where there's room; sitting high, below it.
            VStack(spacing: 7) {
                if low { extras(low: true) }
                pill
                if !low { extras(low: false) }
            }
            // Where the pill actually is: only that area takes the mouse, the rest of the
            // window lets clicks through to whatever is underneath.
            .background(GeometryReader { proxy in
                Color.clear.preference(key: PilotCapsuleContentFrameKey.self, value: proxy.frame(in: .global))
            })

            if !low { Spacer(minLength: 0) }
        }
        .padding(low ? .bottom : .top, PilotLayout.capsuleInset)
        .frame(width: PilotCapsuleWindow.size.width, height: PilotCapsuleWindow.size.height, alignment: low ? .bottom : .top)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: showsField)
        .animation(.spring(response: 0.32, dampingFraction: 0.85), value: controller.overlay.countdown)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: statusText)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: fieldWidth)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: statusWidth)
        .onChange(of: showsField) { _, field in
            if field { controller.focusCapsuleForTyping(); focusSoon() }
        }
        .onChange(of: fieldFocused) { _, focused in
            // Leaving an empty field goes straight back to voice.
            if !focused, controller.draft.isEmpty { controller.showsTextField = false }
        }
        .onPreferenceChange(PilotCapsuleContentFrameKey.self) { frame in
            MainActor.assumeIsolated { controller.capsuleContentFrame = frame }
        }
        .contextMenu {
            Button("Put Back in Place") { controller.resetCapsulePosition() }
            Button("Skyfall Settings…") { controller.store?.openSettings(section: .general) }
            Button("Hide Skyfall") { controller.dismiss() }
        }
    }

    /// The countdown before a risky action, a missing permission, and the timings line.
    @ViewBuilder
    private func extras(low: Bool) -> some View {
        let anchor: UnitPoint = low ? .bottom : .top
        if controller.settings.showTimings, low, let timing = controller.timings.last { timingLine(timing.summary) }
        if let countdown = controller.overlay.countdown {
            PilotCountdownView(countdown: countdown, controller: controller)
                .transition(.scale(scale: 0.9, anchor: anchor).combined(with: .opacity))
        } else if let problem = controller.permissionProblem {
            PilotHintPill(text: problem, symbol: "lock.shield")
                .onTapGesture { controller.store?.openSettings(section: .general) }
        }
        if controller.settings.showTimings, !low, let timing = controller.timings.last { timingLine(timing.summary) }
    }

    private func timingLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule)
    }

    /// Drags the whole capsule around the screen.
    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { _ in controller.dragCapsule() }
            .onEnded { _ in controller.endCapsuleDrag() }
    }

    /// Voice is the default; the text field only appears from the keyboard button.
    private var showsField: Bool {
        if controller.phase == .confirming { return false }
        return controller.showsTextField
    }

    private func focusSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            fieldFocused = true
        }
    }

    // MARK: Pill

    static let fieldFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
    static let pillHeight: CGFloat = 32
    static let buttonSize: CGFloat = 26

    /// One glass capsule for both typing and status. Only what's inside changes (a quick fade),
    /// while the capsule itself stretches or shrinks to the new width, so sending, working and
    /// coming back to the box read as one thing changing, not one pill swapped for another.
    ///
    /// The glass is Apple's own interactive glass, but drawn as a layer behind the content rather
    /// than around it. Around it, the press effect carried the text field with it (the text jumped)
    /// and lit up the placeholder. Behind it, the glass swells by itself and the text stays still.
    /// For that the glass has to get the press, so only the buttons take clicks: the words and the
    /// text field let them through, and a click on the pill puts the keyboard back in the field.
    private var pill: some View {
        ZStack(alignment: showsField ? .leading : .center) {
            if showsField {
                fieldContent
                    .frame(width: fieldWidth, height: Self.pillHeight)
                    .transition(.opacity)
            } else {
                statusContent
                    .fixedSize()
                    .transition(.opacity)
            }
        }
        .frame(width: showsField ? fieldWidth : statusWidth, height: Self.pillHeight, alignment: showsField ? .leading : .center)
        // The status's own width, measured even while the field is up, so the capsule always
        // knows where it's going.
        .background {
            statusContent
                .fixedSize()
                .hidden()
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { statusWidth = $0 }
        }
        .clipShape(Capsule())
        .background {
            Capsule()
                .fill(.clear)
                .contentShape(Capsule())
                .glassEffect(.regular.interactive(), in: .capsule)
        }
        .simultaneousGesture(moveGesture, including: showsField ? .subviews : .all)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pillFrame = $0 }
        .onAppear { watchClicks() }
        .onDisappear { if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }; clickMonitor = nil }
        .help(showsField ? "" : "Drag to move")
    }

    /// The text field lets clicks through to the glass, so a click on the pill while typing gives
    /// the field the keyboard again (after clicking away with something already typed).
    private func watchClicks() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated {
                guard showsField, let window = event.window as? PilotCapsuleWindow, let content = window.contentView else { return }
                // The window's own points, flipped to SwiftUI's top-left ones.
                let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
                if pillFrame.contains(point) {
                    controller.focusCapsuleForTyping()
                    fieldFocused = true
                }
            }
            return event
        }
    }

    /// Starts short and grows with what you type, up to a cap.
    private var fieldWidth: CGFloat {
        let text = controller.draft.isEmpty ? placeholder : controller.draft
        let measured = (text as NSString).size(withAttributes: [.font: Self.fieldFont]).width
        return min(max(measured + 56, 200), 400)
    }

    private var fieldContent: some View {
        HStack(spacing: 4) {
            TextField(placeholder, text: $controller.draft)
                .textFieldStyle(.plain)
                .font(Font(Self.fieldFont))
                .focused($fieldFocused)
                .onSubmit { controller.submit() }
                .onExitCommand { controller.showsTextField = false; controller.draft = "" }
                .allowsHitTesting(false)
                .padding(.leading, 14)

            if controller.draft.isEmpty, controller.settings.listening != .typeOnly {
                PilotPillIconButton(symbol: "mic.fill", help: "Back to voice") {
                    controller.showsTextField = false
                    if !controller.isListening { controller.startListening() }
                }
            } else {
                PilotPillIconButton(symbol: "arrow.up", help: "Send", prominent: true) { controller.submit() }
            }
        }
        .padding(.trailing, 3)
    }

    private var placeholder: String {
        switch controller.phase {
        case .awaitingReply: "Reply to Skyfall"
        case .paused: "What next?"
        default: "Type a request"
        }
    }

    /// What Pilot is doing on the left (nothing in Standby), then the mic and the keyboard (or
    /// stop, or Done) side by side with a thin line between them.
    private var statusContent: some View {
        HStack(spacing: 0) {
            if let statusText {
                HStack(spacing: 7) {
                    if !controller.liveTranscript.isEmpty {
                        PilotWaveform(level: controller.micLevel, color: .primary)
                            .frame(width: 14, height: 11)
                    }
                    Text(statusText)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
                .padding(.leading, 11)
                .padding(.trailing, 7)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            let listens = controller.settings.listening != .typeOnly
            if listens {
                PilotPillIconButton(symbol: controller.isListening ? "mic.fill" : "mic.slash.fill", help: controller.isListening ? "Mute" : "Unmute",
                                    tint: controller.isListening ? nil : .red) { controller.toggleListening() }
                Capsule()
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 1, height: 15)
                    .padding(.horizontal, 2)
                    .allowsHitTesting(false)
            }
            Group {
                if controller.isRunning || controller.phase == .confirming {
                    PilotStopRing { controller.stop() }
                        .frame(width: Self.buttonSize, height: Self.buttonSize)
                } else if controller.isDictating {
                    PilotDoneButton { controller.endDictation("the Done button") }
                        .padding(.horizontal, 2)
                } else {
                    PilotPillIconButton(symbol: "keyboard", help: "Type instead") { controller.showsTextField = true }
                }
            }
        }
        .padding(.horizontal, 3)
        .frame(height: Self.pillHeight)
    }

    /// Listening while you're talking (even mid-task), Working while Pilot acts, Waiting while it
    /// waits on purpose, Dictating while it writes down what you say. Nothing in Standby, muted
    /// or not: the icons say it. Never your words or Pilot's output.
    private var statusText: String? {
        let working = controller.isRunning || controller.phase == .confirming
        // It has to be plain, also while you talk, that your words are being typed.
        if controller.isDictating, !working { return "Dictating" }
        if controller.isHeldToTalk || !controller.liveTranscript.isEmpty { return "Listening" }
        if controller.phase == .waiting, let left = controller.waitLeft { return left >= 60 ? String(format: "Waiting %d:%02d", left / 60, left % 60) : "Waiting \(left)s" }
        // Until the screen has stopped moving, how long is still to be seen.
        if controller.phase == .waiting { return "Waiting" }
        if working { return "Working" }
        return controller.trialProgress
    }
}

// MARK: - Pieces

/// The drawn part of the capsule, in the window's (top-left) coordinates.
struct PilotCapsuleContentFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        guard !next.isEmpty else { return }
        value = value.isEmpty ? next : value.union(next)
    }
}

/// Skyfall's mark: a glossy blue orb with a pointer. It breathes while listening and, while
/// working, tilts and turns in 3D with the light and the pointer sliding across its surface.
struct PilotMark: View {
    var phase: PilotPhase
    var level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !animating)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let working = (phase == .thinking || phase == .acting) && !reduceMotion
            let pulse = animating ? (phase == .listening ? 0.05 + 0.14 * level : 0.03 * sin(t * 3.2)) : 0
            // A slow wobble around a drifting axis: reads as a sphere turning toward the light.
            let tiltX = working ? sin(t * 1.9) : 0
            let tiltY = working ? cos(t * 1.4) : 0
            let tilt = working ? 22 * sqrt(tiltX * tiltX + tiltY * tiltY) / 1.414 : 0
            ZStack {
                Circle()
                    .fill(Color(red: 0.20, green: 0.52, blue: 1).opacity(animating ? 0.45 : 0.22))
                    .blur(radius: 8)
                    .scaleEffect(1.0 + pulse * 1.4)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(red: 0.66, green: 0.88, blue: 1), Color(red: 0.24, green: 0.58, blue: 1), Color(red: 0.06, green: 0.27, blue: 0.80)],
                            center: UnitPoint(x: 0.38 - tiltY * 0.12, y: 0.30 - tiltX * 0.12), startRadius: 1, endRadius: 26
                        )
                    )
                    .overlay(
                        Circle()
                            .fill(AngularGradient(colors: [.clear, .white.opacity(0.3), .clear, .clear], center: .center, angle: .radians(t * 2.2)))
                            .blur(radius: 3)
                            .opacity(working ? 1 : 0)
                    )
                    .overlay(
                        Ellipse()
                            .fill(LinearGradient(colors: [.white.opacity(0.78), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                            .frame(width: 22, height: 12)
                            .offset(x: -tiltY * 4, y: -9 - tiltX * 3)
                            .blur(radius: 0.6)
                    )
                    .overlay(Circle().strokeBorder(.white.opacity(0.55), lineWidth: 0.8))
                    .scaleEffect(1 + pulse)
                    .shadow(color: Color(red: 0.05, green: 0.2, blue: 0.6).opacity(0.35), radius: 4, y: 2)
                glyph
                    .offset(x: tiltY * 3, y: tiltX * 3)
                    .scaleEffect(1 + pulse * 0.5)
            }
            .rotation3DEffect(.degrees(tilt), axis: (x: tiltX, y: -tiltY, z: 0), perspective: 0.55)
            .offset(y: working ? -1.5 * sin(t * 2.6) : 0)
        }
    }

    private var animating: Bool {
        switch phase {
        case .thinking, .acting, .listening, .confirming: true
        default: false
        }
    }

    @ViewBuilder
    private var glyph: some View {
        let ink = Color(red: 0.03, green: 0.12, blue: 0.35)
        switch phase {
        case .done:
            Image(systemName: "checkmark").font(.system(size: 12, weight: .heavy)).foregroundStyle(ink)
        case .failed:
            Image(systemName: "exclamationmark").font(.system(size: 13, weight: .heavy)).foregroundStyle(ink)
        default:
            Image(systemName: "cursorarrow")
                .font(.system(size: 15, weight: .black))
                .foregroundStyle(ink)
                .offset(x: 1, y: 1)
        }
    }
}

/// A dark ring with a white centre square: stop.
struct PilotStopRing: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color.primary.opacity(hovering ? 0.75 : 0.88))
                RoundedRectangle(cornerRadius: 1.8).fill(Color(nsColor: .windowBackgroundColor)).frame(width: 7.5, height: 7.5)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Stop (Esc Esc)")
        .accessibilityLabel("Stop")
    }
}

/// Ends a dictation. A word rather than a symbol, because it has to be found at once.
struct PilotDoneButton: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text("Done")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .padding(.horizontal, 9)
                .frame(height: 20)
                .background(Color.primary.opacity(hovering ? 0.75 : 0.88), in: .capsule)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Stop dictating (Esc)")
        .accessibilityLabel("Stop dictating")
    }
}

struct PilotPillIconButton: View {
    var symbol: String
    var help: String
    var prominent = false
    var tint: Color?
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 12.5 : 13.5, weight: prominent ? .bold : .medium))
                .foregroundStyle(prominent ? Color.white : tint ?? Color.primary)
                .frame(width: PilotCapsuleView.buttonSize, height: PilotCapsuleView.buttonSize)
                .background(Circle().fill(prominent ? Color.accentColor : Color.primary.opacity(hovering ? 0.1 : 0.0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Small black hint pills under the capsule.
struct PilotHintPill: View {
    var text: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            }
            Text(text).font(.system(size: 11, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: 380)
    }
}

struct PilotWaveform: View {
    var level: Double
    var color: Color = .white

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    let wave = 0.5 + 0.5 * sin(t * 9 + Double(i) * 1.3)
                    let height = 3 + 9 * min(1, level * 1.4) * (0.45 + 0.55 * wave)
                    Capsule().fill(color).frame(width: 2.2, height: max(3, height))
                }
            }
        }
    }
}

/// The pause before a risky action: what's about to happen and a draining ring. There are no
/// buttons: reaching for one moves the mouse, and that stops it.
struct PilotCountdownView: View {
    var countdown: PilotOverlayModel.Countdown
    var controller: PilotController

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let elapsed = timeline.date.timeIntervalSince(countdown.start)
            let remaining = max(0, countdown.total - elapsed)
            HStack(spacing: 10) {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: remaining / max(0.1, countdown.total))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(Int(ceil(remaining)))")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                .frame(width: 24, height: 24)

                Text(countdown.message)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)

                Text("Move the mouse to stop")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.leading, 8)
            .padding(.trailing, 14)
            .frame(height: 34)
            .glassEffect(.regular, in: .capsule)
        }
    }
}

struct PilotPillButtonStyle: ButtonStyle {
    var prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(Capsule().fill(prominent ? Color.accentColor.opacity(configuration.isPressed ? 0.8 : 1) : Color.primary.opacity(configuration.isPressed ? 0.2 : 0.1)))
    }
}
