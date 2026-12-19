import AppKit
import QuartzCore

/// The glow around the screen while Skyfall works, in a window of its own.
///
/// It used to be a SwiftUI view in the overlay, redrawn 60 times a second with two full-screen blurs.
/// On an iMac that made everything lag as soon as it was switched on (19 December 2026). Now it's a few
/// Core Animation layers drawn once: the window server keeps them, nothing is redrawn while it shows,
/// and the screen capture sees no change. Brighter while Claude thinks, a little calmer while it acts.
///
/// Its colours were pale blues that vanished on white windows, so in Light mode they're deeper and
/// stronger.
@MainActor
final class PilotGlow {
    private let model: PilotOverlayModel
    private var window: NSPanel?
    private var container: CALayer?
    private var lastBounds: CGRect = .zero
    private var lastDark: Bool?

    init(model: PilotOverlayModel) {
        self.model = model
        track()
    }

    private func track() {
        withObservationTracking {
            _ = (model.showsEdgeGlow, model.isActive, model.isThinking, model.displayBounds)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.track()
            }
        }
    }

    private func update() {
        guard model.showsEdgeGlow, model.isActive, model.displayBounds.width > 0 else {
            window?.orderOut(nil)
            return
        }
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if window == nil || model.displayBounds != lastBounds || dark != lastDark { build(dark: dark) }
        container?.opacity = model.isThinking ? 1 : 0.72
        window?.orderFrontRegardless()
    }

    private func build(dark: Bool) {
        let frame = PilotGeometry.appKitRect(fromGlobal: model.displayBounds)
        let window = self.window ?? Self.makeWindow()
        window.setFrame(frame, display: false)
        let host = NSView(frame: CGRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        let container = CALayer()
        container.frame = host.bounds
        for layer in Self.layers(in: host.bounds, dark: dark) { container.addSublayer(layer) }
        host.layer?.addSublayer(container)
        window.contentView = host
        self.window = window
        self.container = container
        lastBounds = model.displayBounds
        lastDark = dark
    }

    private static func makeWindow() -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        // Just under the overlay with the pointer and drawings.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        // For the user's eyes only: never in Skyfall's own screenshots, nor what Claude and Jev see.
        window.sharingType = .none
        return window
    }

    /// A soft glow just inside the screen's edge and a thin line of colour along it.
    static func layers(in bounds: CGRect, dark: Bool) -> [CALayer] {
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = CGPath(roundedRect: inset, cornerWidth: 14, cornerHeight: 14, transform: nil)
        let colours: [NSColor] = dark
            ? [NSColor(red: 0.36, green: 0.62, blue: 1.0, alpha: 1), NSColor(red: 0.55, green: 0.86, blue: 1.0, alpha: 1), NSColor(red: 0.62, green: 0.52, blue: 1.0, alpha: 1)]
            : [NSColor(red: 0.0, green: 0.40, blue: 1.0, alpha: 1), NSColor(red: 0.0, green: 0.62, blue: 0.95, alpha: 1), NSColor(red: 0.42, green: 0.22, blue: 0.98, alpha: 1)]

        // The glow: a stroke whose shadow spreads inwards. With a fixed shadow path it's drawn once.
        let glow = CAShapeLayer()
        glow.frame = bounds
        glow.path = path
        glow.fillColor = nil
        glow.strokeColor = colours[0].withAlphaComponent(dark ? 0.55 : 0.85).cgColor
        glow.lineWidth = dark ? 4 : 5
        glow.shadowColor = colours[0].cgColor
        glow.shadowOpacity = dark ? 0.95 : 1
        glow.shadowRadius = dark ? 16 : 14
        glow.shadowOffset = .zero
        glow.shadowPath = path.copy(strokingWithWidth: dark ? 6 : 8, lineCap: .round, lineJoin: .round, miterLimit: 1)

        // The line: colours going round the screen, through a thin mask.
        let line = CAGradientLayer()
        line.type = .conic
        line.frame = bounds
        line.startPoint = CGPoint(x: 0.5, y: 0.5)
        line.endPoint = CGPoint(x: 1, y: 0.5)
        line.colors = (colours + [colours[0]]).map(\.cgColor)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = path
        mask.fillColor = nil
        mask.strokeColor = NSColor.white.cgColor
        mask.lineWidth = dark ? 2 : 2.5
        line.mask = mask
        line.opacity = dark ? 0.85 : 1

        return [glow, line]
    }
}
