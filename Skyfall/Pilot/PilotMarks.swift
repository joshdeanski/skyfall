import AppKit
import CoreGraphics
import Foundation

/// The colours Pilot draws in on the screen.
enum PilotInk: String, CaseIterable, Equatable, Sendable {
    case yellow, red, green, blue, orange, purple, white

    var rgb: (red: Double, green: Double, blue: Double) {
        switch self {
        case .yellow: (1.0, 0.82, 0.18)
        case .red: (1.0, 0.33, 0.30)
        case .green: (0.28, 0.85, 0.45)
        case .blue: (0.36, 0.62, 1.0)
        case .orange: (1.0, 0.58, 0.18)
        case .purple: (0.72, 0.48, 1.0)
        case .white: (1.0, 1.0, 1.0)
        }
    }
}

/// Something Pilot draws over the screen to show or explain a thing, as it's asked for. Places are in
/// the pixels of the screenshot Claude has until they're turned into points on the display.
struct PilotAnnotation: Equatable, Sendable {
    enum Kind: String, CaseIterable, Equatable, Sendable {
        case ring, box, arrow, line, label, note, list
        /// A label outside the window, with an arrow to the thing it's about. For explaining the parts
        /// of a window: labels put beside small buttons covered each other and the window (18 December 2026).
        case callout
    }

    var kind: Kind
    /// The thing it's about, as it looks on screen. It's found there when it's drawn.
    var what: String?
    /// [x0, y0, x1, y1]: the thing it's about, or where a note or list goes.
    var area: CGRect?
    var from: CGPoint?, to: CGPoint?
    var text: String?
    var items: [String] = []
    var ticked: Set<Int> = []
    var ink: PilotInk = .yellow
    /// The number of a drawing this one takes the place of, such as a list with one more item ticked.
    var replaces: Int?
    /// What it's about, for the list of drawings, when it wasn't found by `what`.
    var about: String?
}

/// A drawing as it is on the display, in points. `number` is how it's spoken of: "#2".
struct PilotDrawn: Equatable, Sendable {
    var number: Int
    var kind: PilotAnnotation.Kind
    var about: String
    var text: String?
}

/// Where drawings go on the display, and how their list reads for Claude.
enum PilotMarkLayout {
    static let labelFont: CGFloat = 14
    static let noteFont: CGFloat = 13
    static let cardPadding = CGSize(width: 11, height: 7)
    static let gap: CGFloat = 12

    /// A ring a little larger than the thing, so it goes round it rather than through it.
    static func ring(around thing: CGRect) -> CGRect {
        let outside = thing.insetBy(dx: -max(8, thing.width * 0.16), dy: -max(7, thing.height * 0.32))
        let width = max(outside.width, 40), height = max(outside.height, 34)
        return CGRect(x: outside.midX - width / 2, y: outside.midY - height / 2, width: width, height: height)
    }

    /// A box with a little room around the thing.
    static func box(around thing: CGRect) -> CGRect { thing.insetBy(dx: -6, dy: -5) }

    /// The size of a card holding `text`: as narrow as the text allows, up to `maxWidth`.
    static func cardSize(_ text: String, fontSize: CGFloat, maxWidth: CGFloat, bold: Bool = false) -> CGSize {
        let font = NSFont.systemFont(ofSize: fontSize, weight: bold ? .semibold : .regular)
        let inner = max(40, maxWidth - cardPadding.width * 2)
        let rect = (text as NSString).boundingRect(with: CGSize(width: inner, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return CGSize(width: ceil(min(inner, rect.width)) + cardPadding.width * 2 + 2, height: ceil(rect.height) + cardPadding.height * 2)
    }

    /// The size of a list: its title, then one line or more per item, each with room for its tick.
    static func listSize(title: String?, items: [String]) -> CGSize {
        let width: CGFloat = 300, tick: CGFloat = 22
        var height = cardPadding.height * 2
        if let title, !title.isEmpty { height += cardSize(title, fontSize: noteFont, maxWidth: width, bold: true).height - cardPadding.height * 2 + 4 }
        for item in items { height += cardSize(item, fontSize: noteFont, maxWidth: width - tick).height - cardPadding.height * 2 + 3 }
        let widest = ([title ?? ""] + items).map { cardSize($0, fontSize: noteFont, maxWidth: width - tick).width }.max() ?? 120
        return CGSize(width: min(width, max(140, widest + tick)), height: height)
    }

    /// Where a card of `size` goes next to `thing`: on the first side it fits, clear of what's drawn
    /// already. `sides` in the order to try them.
    static func place(_ size: CGSize, beside thing: CGRect, on display: CGRect, avoiding taken: [CGRect], sides: [Side] = [.right, .left, .below, .above]) -> CGRect {
        let room = display.insetBy(dx: 8, dy: 8)
        var best: (frame: CGRect, covered: CGFloat)?
        for side in sides {
            var frame: CGRect
            switch side {
            case .right: frame = CGRect(x: thing.maxX + gap, y: thing.midY - size.height / 2, width: size.width, height: size.height)
            case .left: frame = CGRect(x: thing.minX - gap - size.width, y: thing.midY - size.height / 2, width: size.width, height: size.height)
            case .below: frame = CGRect(x: thing.midX - size.width / 2, y: thing.maxY + gap, width: size.width, height: size.height)
            case .above: frame = CGRect(x: thing.midX - size.width / 2, y: thing.minY - gap - size.height, width: size.width, height: size.height)
            }
            // Past anything drawn already on that side, as cards stack up.
            for _ in 0..<4 {
                guard let other = taken.first(where: { $0.intersects(frame) }) else { break }
                switch side {
                case .right: frame.origin.x = other.maxX + gap
                case .left: frame.origin.x = other.minX - gap - size.width
                case .below: frame.origin.y = other.maxY + gap
                case .above: frame.origin.y = other.minY - gap - size.height
                }
            }
            let fits = room.contains(frame)
            frame.origin.x = min(max(frame.minX, room.minX), room.maxX - size.width)
            frame.origin.y = min(max(frame.minY, room.minY), room.maxY - size.height)
            let covered = (taken + [thing]).reduce(CGFloat(0)) { sum, other in
                let shared = frame.intersection(other)
                return sum + (shared.isNull ? 0 : shared.width * shared.height)
            }
            if fits, covered < 1 { return frame }
            let penalty = covered + (fits ? 0 : size.width * size.height)
            if best == nil || penalty < best!.covered { best = (frame, penalty) }
        }
        return best?.frame ?? CGRect(origin: CGPoint(x: room.midX - size.width / 2, y: room.midY - size.height / 2), size: size)
    }

    enum Side { case right, left, below, above }

    /// A callout's label: outside `window`, on the side nearer `thing` when there's room on the screen,
    /// level with it or as near as the labels already there allow, with an arrow from the label to it.
    /// nil when neither side of the window has room.
    static func callout(_ size: CGSize, for thing: CGRect, window: CGRect, on display: CGRect, avoiding taken: [CGRect]) -> (card: CGRect, from: CGPoint, to: CGPoint)? {
        let room = display.insetBy(dx: gap, dy: gap)
        let left = window.minX - room.minX - gap, right = room.maxX - window.maxX - gap
        let sides = (thing.midX < window.midX ? [true, false] : [false, true]).filter { ($0 ? left : right) >= size.width }
        for onLeft in sides {
            let x = onLeft ? window.minX - gap - size.width : window.maxX + gap
            let level = thing.midY - size.height / 2
            // Level with the thing, else the nearest free place above or below it.
            let tries = (0..<60).flatMap { step -> [CGFloat] in
                let offset = CGFloat(step) * (size.height / 2 + 2)
                return step == 0 ? [level] : [level + offset, level - offset]
            }
            for y in tries {
                let card = CGRect(x: x, y: y, width: size.width, height: size.height)
                guard room.contains(card), !taken.contains(where: { $0.insetBy(dx: -3, dy: -3).intersects(card) }) else { continue }
                let from = CGPoint(x: onLeft ? card.maxX + 2 : card.minX - 2, y: card.midY)
                return (card, from, tip(from: from, to: thing))
            }
        }
        return nil
    }

    /// Where an arrow ends: just short of the thing's edge, on the way from `from`.
    static func tip(from: CGPoint, to thing: CGRect) -> CGPoint {
        let centre = CGPoint(x: thing.midX, y: thing.midY)
        let dx = from.x - centre.x, dy = from.y - centre.y
        guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return centre }
        // Out from the middle to the edge of the box, then a little further.
        let scale = min(thing.width / 2 / max(abs(dx), 0.001), thing.height / 2 / max(abs(dy), 0.001))
        let length = hypot(dx, dy), extra = min(8, length * 0.1)
        return CGPoint(x: centre.x + dx * scale + dx / length * extra, y: centre.y + dy * scale + dy / length * extra)
    }

    /// Where an arrow to `thing` starts when nobody said: up and to the left of it, or wherever there's room.
    static func start(towards thing: CGRect, on display: CGRect) -> CGPoint {
        let room = display.insetBy(dx: 30, dy: 30)
        for (dx, dy) in [(-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (1.0, 1.0)] {
            let spot = CGPoint(x: thing.midX + dx * (thing.width / 2 + 110), y: thing.midY + dy * (thing.height / 2 + 80))
            if room.contains(spot) { return spot }
        }
        return CGPoint(x: room.midX, y: room.midY)
    }

    /// For Claude: what's drawn now, by number.
    static func listing(_ drawn: [PilotDrawn]) -> String {
        guard !drawn.isEmpty else { return "Nothing of yours is drawn on the screen now." }
        func one(_ d: PilotDrawn) -> String {
            let words = d.text.map { " “\($0.replacingOccurrences(of: "\n", with: " ").prefix(60))”" } ?? ""
            switch d.kind {
            case .ring, .box: return "#\(d.number) \(d.kind.rawValue) around \(d.about)" + words
            case .arrow, .line: return "#\(d.number) \(d.kind.rawValue) to \(d.about)" + words
            case .label, .note, .list: return "#\(d.number) \(d.kind.rawValue)\(words)" + (d.about.isEmpty ? "" : " by \(d.about)")
            case .callout: return "#\(d.number) callout\(words)" + (d.about.isEmpty ? "" : " pointing at \(d.about)")
            }
        }
        return "Drawn on the screen by you, until taken away with `erase`: " + drawn.map(one).joined(separator: "; ") + ". You don't see them in screenshots."
    }
}
