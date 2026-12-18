import AppKit
import Observation
import SwiftUI

// MARK: - Overlay state

/// Everything drawn over the desktop while the pilot works: its cursor halo and trail, click
/// ripples, annotations, the text bubble and the safety countdown. Positions are global
/// CoreGraphics points (top-left origin).
@MainActor
@Observable
final class PilotOverlayModel {
    struct Ripple: Identifiable, Equatable {
        let id = UUID()
        var point: CGPoint
        var isRight: Bool
        var start: Date
    }

    struct Drawing: Identifiable, Equatable {
        var id = UUID()
        var shape: PilotScreenShape
        var label: String?
        var start: Date
        /// How Claude and the user speak of it: "#2". 0 for the older kind.
        var number = 0
        var ink: PilotInk = .blue
        /// What it's about, for the list Claude gets.
        var about = ""
        var kind: PilotAnnotation.Kind?
        /// A callout's arrow, from its card to what it's about.
        var pointerFrom: CGPoint?
        var pointerTo: CGPoint?
    }

    struct Bubble: Equatable {
        var id = UUID()
        var text: String
        var anchor: CGPoint?
        var start: Date
        /// Where the card goes (global, top-left) and its size, picked when it's shown so it
        /// stays clear of what matters on screen.
        var origin: CGPoint = .zero
        var size: CGSize = .zero
    }

    struct Countdown: Equatable {
        var message: String
        var total: Double
        var start: Date
    }

    var displayBounds: CGRect = .zero
    var isActive = false
    var cursor: CGPoint?
    var cursorTrail: [CGPoint] = []
    var lastCursorMoveAt: Date = .distantPast
    var ripples: [Ripple] = []
    var drawings: [Drawing] = []
    var bubble: Bubble?
    var bubbleStyle = PilotBubbleStyle()
    var countdown: Countdown?
    /// Shown faintly while the model is thinking, so the screen feels alive between actions.
    var isThinking = false
    /// Optional effects (off by default, like the reference: it uses the normal pointer).
    var showsCursorEffects = false
    /// Draw Pilot's own cursor (used when it doesn't move your real pointer).
    var showsOwnCursor = true
    var showsEdgeGlow = false
    /// The drawing under the user's pointer, outlined a little stronger while its clear button shows.
    var hoveredDrawing: UUID?

    /// Whether anything is on screen that needs animating.
    var needsAnimation: Bool {
        isActive || !drawings.isEmpty || !ripples.isEmpty
    }

    func movedCursor(to point: CGPoint) {
        cursor = point
        lastCursorMoveAt = Date()
        cursorTrail.append(point)
        if cursorTrail.count > 18 { cursorTrail.removeFirst(cursorTrail.count - 18) }
    }

    func clicked(at point: CGPoint, right: Bool) {
        ripples.append(Ripple(point: point, isRight: right, start: Date()))
        if ripples.count > 6 { ripples.removeFirst(ripples.count - 6) }
    }

    func pruneExpired(now: Date = Date()) {
        ripples.removeAll { now.timeIntervalSince($0.start) > 0.8 }
        if now.timeIntervalSince(lastCursorMoveAt) > 0.35, !cursorTrail.isEmpty {
            cursorTrail.removeAll()
        }
    }

    func reset() {
        cursor = nil
        cursorTrail = []
        ripples = []
        drawings = []
        hoveredDrawing = nil
        bubble = nil
        countdown = nil
        isThinking = false
    }
}

// MARK: - Window

/// A click-through, transparent window covering one display, above everything except the capsule.
final class PilotOverlayWindow: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Overlay view

struct PilotOverlayView: View {
    let model: PilotOverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !model.needsAnimation)) { timeline in
            let now = timeline.date
            ZStack(alignment: .topLeading) {
                if model.showsEdgeGlow {
                    PilotEdgeGlow(time: now.timeIntervalSinceReferenceDate, thinking: model.isThinking, reduceMotion: reduceMotion)
                        .opacity(model.isActive ? 1 : 0)
                }

                Canvas { context, _ in
                    if model.showsCursorEffects { drawTrail(&context, now: now) }
                    drawRipples(&context, now: now)
                    drawShapes(&context, now: now)
                    if model.showsCursorEffects { drawCursorHalo(&context, now: now) }
                    if model.showsOwnCursor { drawOwnCursor(&context) }
                }

                ForEach(model.drawings) { drawing in
                    let appear = reduceMotion ? 1 : min(1, now.timeIntervalSince(drawing.start) / 0.22)
                    switch drawing.shape {
                    case .card(let frame):
                        PilotMarkCard(text: drawing.label ?? "", ink: drawing.ink, big: drawing.kind == .label || drawing.kind == .callout, appear: appear)
                            .frame(width: frame.width, height: frame.height)
                            .position(local(CGPoint(x: frame.midX, y: frame.midY)))
                    case .list(let frame, let items, let ticked):
                        PilotMarkList(title: drawing.label, items: items, ticked: ticked, ink: drawing.ink, appear: appear)
                            .frame(width: frame.width, height: frame.height)
                            .position(local(CGPoint(x: frame.midX, y: frame.midY)))
                    default:
                        if let label = drawing.label, !label.isEmpty {
                            PilotAnnotationLabel(text: label, appear: appear)
                                .position(labelPosition(for: drawing))
                        }
                    }
                }

            }
            .frame(width: model.displayBounds.width, height: model.displayBounds.height, alignment: .topLeading)
            .onChange(of: timeline.date) { _, date in
                model.pruneExpired(now: date)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    private func local(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - model.displayBounds.minX, y: p.y - model.displayBounds.minY)
    }

    private func labelPosition(for drawing: PilotOverlayModel.Drawing) -> CGPoint {
        switch drawing.shape {
        case .box(let rect): return local(CGPoint(x: rect.midX, y: rect.minY - 22))
        case .circle(let center, let radius): return local(CGPoint(x: center.x, y: center.y - radius - 22))
        case .arrow(let from, _), .line(let from, _): return local(CGPoint(x: from.x, y: from.y - 20))
        case .label(let at): return local(at)
        case .ring(let rect): return local(CGPoint(x: rect.midX, y: rect.minY - 22))
        case .card(let rect), .list(let rect, _, _): return local(CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    private func color(_ drawing: PilotOverlayModel.Drawing) -> Color {
        let rgb = drawing.ink.rgb
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    private static let ink = Color(red: 0.36, green: 0.62, blue: 1.0)
    private static let inkSoft = Color(red: 0.58, green: 0.80, blue: 1.0)

    private func drawCursorHalo(_ context: inout GraphicsContext, now: Date) {
        guard let cursor = model.cursor else { return }
        let p = local(cursor)
        let sinceMove = now.timeIntervalSince(model.lastCursorMoveAt)
        // The halo swells while moving and settles to a soft ring at rest.
        let moving = max(0, 1 - sinceMove / 0.4)
        let breathe = reduceMotion ? 0 : 0.5 + 0.5 * sin(now.timeIntervalSinceReferenceDate * 3.1)
        let radius = 15 + 7 * moving + 2 * breathe
        let glowRect = CGRect(x: p.x - radius * 1.9, y: p.y - radius * 1.9, width: radius * 3.8, height: radius * 3.8)
        context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [Self.ink.opacity(0.30 + 0.15 * moving), Self.ink.opacity(0.08), .clear]),
                center: p, startRadius: 0, endRadius: radius * 1.9
            )
        )
        let ring = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
        context.stroke(Path(ellipseIn: ring), with: .color(Self.inkSoft.opacity(0.85)), lineWidth: 1.6)
        let dot = CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)
        context.fill(Path(ellipseIn: dot), with: .color(Self.inkSoft.opacity(0.9)))
    }

    /// Pilot's cursor: a small dark arrowhead with a thick, rounded white rim and a soft shadow,
    /// tip on the point it acts on.
    private func drawOwnCursor(_ context: inout GraphicsContext) {
        guard model.isActive, let cursor = model.cursor else { return }
        let tip = local(cursor)
        let arrow = Self.cursorPath(tip: tip)
        var shadowed = context
        shadowed.addFilter(.shadow(color: .black.opacity(0.35), radius: 2.5, x: 0, y: 1.2))
        shadowed.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round))
        context.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round))
        context.fill(arrow, with: .color(Color(white: 0.09)))
    }

    /// An arrowhead pointing up-left with a notched back, about 14 pt across.
    static func cursorPath(tip: CGPoint) -> Path {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 14, y: 5.2), CGPoint(x: 7.2, y: 7.2), CGPoint(x: 5.2, y: 14)]
        var path = Path()
        path.addLines(points.map { CGPoint(x: tip.x + $0.x, y: tip.y + $0.y) })
        path.closeSubpath()
        return path
    }

    private func drawTrail(_ context: inout GraphicsContext, now: Date) {
        let points = model.cursorTrail.map(local)
        guard points.count > 1 else { return }
        let fade = max(0, 1 - now.timeIntervalSince(model.lastCursorMoveAt) / 0.35)
        guard fade > 0 else { return }
        for i in 1..<points.count {
            var segment = Path()
            segment.move(to: points[i - 1])
            segment.addLine(to: points[i])
            let t = Double(i) / Double(points.count)
            context.stroke(
                segment,
                with: .color(Self.inkSoft.opacity(0.55 * t * fade)),
                style: StrokeStyle(lineWidth: 1 + 5 * t, lineCap: .round)
            )
        }
    }

    private func drawRipples(_ context: inout GraphicsContext, now: Date) {
        for ripple in model.ripples {
            let age = now.timeIntervalSince(ripple.start)
            guard age < 0.8 else { continue }
            let t = age / 0.8
            let eased = 1 - pow(1 - t, 3)
            let p = local(ripple.point)
            for (index, delay) in [0.0, 0.12].enumerated() {
                let k = max(0, min(1, (age - delay) / (0.8 - delay)))
                guard k > 0 else { continue }
                let spread: Double = 1 - pow(1 - k, 3)
                let r = CGFloat(8 + 34 * spread)
                let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                let color: Color = ripple.isRight ? Color.purple : Self.ink
                let strength: Double = index == 0 ? 0.9 : 0.5
                let width: CGFloat = index == 0 ? 2.2 : 1.4
                context.stroke(Path(ellipseIn: rect), with: .color(color.opacity((1 - k) * strength)), lineWidth: width)
            }
            let core = 10 * (1 - eased)
            if core > 0.5 {
                context.fill(Path(ellipseIn: CGRect(x: p.x - core, y: p.y - core, width: core * 2, height: core * 2)), with: .color(Self.inkSoft.opacity(0.5 * (1 - t))))
            }
        }
    }

    private func drawShapes(_ context: inout GraphicsContext, now: Date) {
        for drawing in model.drawings {
            let age = now.timeIntervalSince(drawing.start)
            // Strokes draw themselves on over ~320 ms.
            let progress = reduceMotion ? 1 : min(1, age / 0.32)
            let eased = 1 - pow(1 - progress, 3)
            let hovered = model.hoveredDrawing == drawing.id
            let ink = color(drawing)
            let style = StrokeStyle(lineWidth: hovered ? 4.2 : 3.2, lineCap: .round, lineJoin: .round)
            // A dark edge under every stroke, so it shows on light and dark alike.
            func stroke(_ path: Path) {
                context.stroke(path, with: .color(.black.opacity(0.35)), style: StrokeStyle(lineWidth: style.lineWidth + 2.4, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(ink), style: style)
            }
            switch drawing.shape {
            case .box(let rect):
                let r = CGRect(origin: local(rect.origin), size: rect.size)
                let path = Path(roundedRect: r, cornerRadius: 10, style: .continuous)
                context.fill(path, with: .color(ink.opacity(0.08 * eased)))
                stroke(path.trimmedPath(from: 0, to: eased))
            case .circle(let center, let radius):
                let c = local(center)
                stroke(Self.loop(in: CGRect(x: c.x - radius * 1.12, y: c.y - radius * 0.92, width: radius * 2.24, height: radius * 1.84)).trimmedPath(from: 0, to: eased))
            case .ring(let rect):
                stroke(Self.loop(in: CGRect(origin: local(rect.origin), size: rect.size)).trimmedPath(from: 0, to: eased))
            case .line(let from, let to):
                var path = Path()
                path.move(to: local(from))
                path.addLine(to: local(to))
                stroke(path.trimmedPath(from: 0, to: eased))
            case .arrow(let from, let to):
                let a = local(from), b = local(to)
                var shaft = Path()
                shaft.move(to: a)
                let mid = CGPoint(x: (a.x + b.x) / 2 + (b.y - a.y) * 0.12, y: (a.y + b.y) / 2 - (b.x - a.x) * 0.12)
                shaft.addQuadCurve(to: b, control: mid)
                stroke(shaft.trimmedPath(from: 0, to: eased))
                if progress >= 0.95 {
                    let angle = atan2(b.y - mid.y, b.x - mid.x)
                    var head = Path()
                    let length: CGFloat = 16
                    head.move(to: CGPoint(x: b.x - length * cos(angle - 0.45), y: b.y - length * sin(angle - 0.45)))
                    head.addLine(to: b)
                    head.addLine(to: CGPoint(x: b.x - length * cos(angle + 0.45), y: b.y - length * sin(angle + 0.45)))
                    stroke(head)
                }
            case .label, .card, .list:
                break
            }
            if let from = drawing.pointerFrom, let to = drawing.pointerTo {
                let a = local(from), b = local(to)
                var shaft = Path()
                shaft.move(to: a)
                shaft.addLine(to: b)
                stroke(shaft.trimmedPath(from: 0, to: eased))
                if progress >= 0.95 {
                    let angle = atan2(b.y - a.y, b.x - a.x)
                    var head = Path()
                    let length: CGFloat = 12
                    head.move(to: CGPoint(x: b.x - length * cos(angle - 0.45), y: b.y - length * sin(angle - 0.45)))
                    head.addLine(to: b)
                    head.addLine(to: CGPoint(x: b.x - length * cos(angle + 0.45), y: b.y - length * sin(angle + 0.45)))
                    stroke(head)
                }
            }
        }
    }

    /// A hand-drawn loop filling `rect`: a little uneven, and overshooting where it began.
    static func loop(in rect: CGRect) -> Path {
        var path = Path()
        let steps = 72
        for i in 0...steps {
            let a = -Double.pi * 0.62 + Double(i) / Double(steps) * Double.pi * 2.12
            let wobble = 1 + 0.035 * sin(a * 3 + 0.7)
            let point = CGPoint(x: rect.midX + CGFloat(cos(a) * wobble) * rect.width / 2, y: rect.midY + CGFloat(sin(a) * wobble) * rect.height / 2)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

/// A soft gradient glow around the screen edges while the pilot is in control.
struct PilotEdgeGlow: View {
    var time: Double
    var thinking: Bool
    var reduceMotion: Bool

    var body: some View {
        let phase = reduceMotion ? 0 : time * (thinking ? 0.9 : 0.35)
        let angle = Angle(radians: phase)
        GeometryReader { geo in
            let gradient = AngularGradient(
                colors: [
                    Color(red: 0.36, green: 0.62, blue: 1.0),
                    Color(red: 0.55, green: 0.86, blue: 1.0),
                    Color(red: 0.62, green: 0.52, blue: 1.0),
                    Color(red: 0.36, green: 0.62, blue: 1.0)
                ],
                center: .center,
                angle: angle
            )
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(gradient, lineWidth: 3)
                    .blur(radius: 14)
                    .opacity(thinking ? 0.9 : 0.65)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(gradient, lineWidth: 1.4)
                    .blur(radius: 2)
                    .opacity(0.55)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

struct PilotAnnotationLabel: View {
    var text: String
    var appear: Double

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color(red: 0.24, green: 0.50, blue: 0.98)))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            .scaleEffect(0.85 + 0.15 * appear)
            .opacity(appear)
    }
}

/// A label or a note drawn on the screen: white words on a dark card, with a stripe of its colour.
struct PilotMarkCard: View {
    var text: String
    var ink: PilotInk
    var big: Bool
    var appear: Double

    var body: some View {
        let rgb = ink.rgb
        Text(text)
            .font(.system(size: big ? PilotMarkLayout.labelFont : PilotMarkLayout.noteFont, weight: big ? .semibold : .regular))
            .foregroundStyle(.white)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, PilotMarkLayout.cardPadding.width)
            .padding(.vertical, PilotMarkLayout.cardPadding.height)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.black.opacity(0.82)))
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color(red: rgb.red, green: rgb.green, blue: rgb.blue)).frame(width: 3).padding(.vertical, 6).padding(.leading, 3)
            }
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .scaleEffect(0.92 + 0.08 * appear)
            .opacity(appear)
    }
}

/// A list drawn on the screen, with a tick against what's done.
struct PilotMarkList: View {
    var title: String?
    var items: [String]
    var ticked: Set<Int>
    var ink: PilotInk
    var appear: Double

    var body: some View {
        let rgb = ink.rgb, colour = Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
        VStack(alignment: .leading, spacing: 3) {
            if let title, !title.isEmpty {
                Text(title).font(.system(size: PilotMarkLayout.noteFont, weight: .semibold)).foregroundStyle(colour).padding(.bottom, 1)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: ticked.contains(index) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ticked.contains(index) ? colour : .white.opacity(0.6))
                        .frame(width: 14)
                    Text(item).font(.system(size: PilotMarkLayout.noteFont)).foregroundStyle(.white.opacity(ticked.contains(index) ? 0.7 : 1))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, PilotMarkLayout.cardPadding.width)
        .padding(.vertical, PilotMarkLayout.cardPadding.height)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.82)))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        .opacity(appear)
    }
}

// MARK: - Bubble

/// The on-screen text reply: a small dark card with modest text, sized by `PilotLayout`. The
/// model can restyle it (`style bg=#… fg=#… size=…`).
struct PilotBubbleView: View {
    var text: String
    var style: PilotBubbleStyle
    var appear: Double

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let foreground = style.foreground.flatMap(Color.init(pilotHex:)) ?? .white
        let size = CGFloat(style.fontSize ?? Double(PilotLayout.bubbleFontSize))
        Text(text)
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(foreground)
            .lineSpacing(PilotLayout.bubbleLineSpacing)
            .multilineTextAlignment(.leading)
            .padding(.leading, PilotLayout.bubblePadding.width)
            .padding(.trailing, PilotLayout.bubblePadding.width + PilotLayout.bubbleCloseRoom)
            .padding(.vertical, PilotLayout.bubblePadding.height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if let background = style.background.flatMap(Color.init(pilotHex:)) {
                    shape.fill(background)
                } else {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(Color.black.opacity(0.72))
                    }
                    .environment(\.colorScheme, .dark)
                }
            }
            .overlay(shape.strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            .scaleEffect(0.96 + 0.04 * appear, anchor: .topLeading)
            .opacity(appear)
    }
}

// MARK: - Reply card window

/// The reply card's own small panel: clickable (close button, hover keeps it up) without
/// taking focus from the app you're in.
final class PilotBubbleWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The reply card with a close button in its corner.
struct PilotBubbleCard: View {
    var text: String
    var style: PilotBubbleStyle
    var width: CGFloat
    var onClose: () -> Void
    var onHover: (Bool) -> Void
    @State private var appear = 0.0
    @State private var closeHovered = false

    var body: some View {
        PilotBubbleView(text: text, style: style, appear: appear)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .overlay(alignment: .topTrailing) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(closeHovered ? 1 : 0.7))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(.white.opacity(closeHovered ? 0.22 : 0.12)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { closeHovered = $0 }
                .padding(.top, 6)
                .padding(.trailing, 6)
                .help("Close")
                .accessibilityLabel("Close")
                .opacity(appear)
            }
            .onHover(perform: onHover)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear { withAnimation(.easeOut(duration: 0.22)) { appear = 1 } }
    }
}

// MARK: - Clear button

/// A tiny panel holding the clear button that appears over a drawing you hover.
final class PilotClearButtonWindow: NSPanel {
    static let size = CGSize(width: 30, height: 30)

    init() {
        super.init(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct PilotClearButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .circle)
        .frame(width: PilotClearButtonWindow.size.width, height: PilotClearButtonWindow.size.height)
        .help("Clear this drawing")
        .accessibilityLabel("Clear drawing")
    }
}

/// The dark, glossy material used by the capsule and bubbles.
struct PilotGlassShape: View {
    var cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(
                LinearGradient(
                    colors: [Color(white: 0.17).opacity(0.92), Color(white: 0.05).opacity(0.94)],
                    startPoint: .top, endPoint: .bottom
                )
            )
            // Glossy top highlight.
            shape.fill(
                LinearGradient(
                    colors: [Color.white.opacity(0.10), .clear],
                    startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55)
                )
            )
        }
        .environment(\.colorScheme, .dark)
    }
}

extension Color {
    /// Parses `#RGB`, `#RRGGBB`, `#RRGGBBAA`, or a few common names.
    init?(pilotHex raw: String) {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let names: [String: String] = [
            "white": "ffffff", "black": "000000", "red": "ff3b30", "orange": "ff9500", "yellow": "ffcc00",
            "green": "34c759", "mint": "00c7be", "teal": "30b0c7", "cyan": "32ade6", "blue": "0a84ff",
            "indigo": "5856d6", "purple": "af52de", "pink": "ff2d55", "brown": "a2845e", "gray": "8e8e93", "grey": "8e8e93"
        ]
        if let named = names[text] { text = named }
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else { return nil }
        let r, g, b, a: Double
        if text.count == 8 {
            r = Double((value >> 24) & 0xff) / 255
            g = Double((value >> 16) & 0xff) / 255
            b = Double((value >> 8) & 0xff) / 255
            a = Double(value & 0xff) / 255
        } else {
            r = Double((value >> 16) & 0xff) / 255
            g = Double((value >> 8) & 0xff) / 255
            b = Double(value & 0xff) / 255
            a = 1
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}
