import AppKit
import CoreGraphics
import Foundation

/// A callout's line from its card to the thing it's about: straight out of the card to the window's edge,
/// then a smooth curve in to the thing. Global points.
struct PilotLeader: Equatable, Sendable {
    /// A cubic Bézier piece, from where the one before it ended.
    struct Piece: Equatable, Sendable {
        var control1: CGPoint
        var control2: CGPoint
        var end: CGPoint
    }

    var start: CGPoint
    var pieces: [Piece]

    var tip: CGPoint { pieces.last?.end ?? start }

    /// Which way it's going where it ends, along the curve: for the arrowhead.
    var endDirection: CGVector {
        guard let last = pieces.last else { return CGVector(dx: 1, dy: 0) }
        let before = pieces.count > 1 ? pieces[pieces.count - 2].end : start
        for point in [last.control2, last.control1, before] {
            let dx = last.end.x - point.x, dy = last.end.y - point.y, length = hypot(dx, dy)
            if length > 0.5 { return CGVector(dx: dx / length, dy: dy / length) }
        }
        return CGVector(dx: 1, dy: 0)
    }

    /// A straight piece from `from` to `end`.
    static func line(from: CGPoint, to end: CGPoint) -> Piece {
        Piece(control1: CGPoint(x: from.x + (end.x - from.x) / 3, y: from.y + (end.y - from.y) / 3),
              control2: CGPoint(x: from.x + (end.x - from.x) * 2 / 3, y: from.y + (end.y - from.y) * 2 / 3), end: end)
    }

    /// Points along it about `step` apart, its start and tip included.
    func points(step: CGFloat = 4) -> [CGPoint] {
        var out = [start], from = start
        for piece in pieces {
            let rough = hypot(piece.control1.x - from.x, piece.control1.y - from.y) + hypot(piece.control2.x - piece.control1.x, piece.control2.y - piece.control1.y)
                + hypot(piece.end.x - piece.control2.x, piece.end.y - piece.control2.y)
            let count = max(1, Int((rough / step).rounded(.up)))
            for i in 1...count { out.append(Self.point(from: from, piece, at: CGFloat(i) / CGFloat(count))) }
            from = piece.end
        }
        return out
    }

    static func point(from p0: CGPoint, _ piece: Piece, at t: CGFloat) -> CGPoint {
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(x: a * p0.x + b * piece.control1.x + c * piece.control2.x + d * piece.end.x,
                       y: a * p0.y + b * piece.control1.y + c * piece.control2.y + d * piece.end.y)
    }

    func offsetBy(dx: CGFloat, dy: CGFloat) -> PilotLeader {
        func move(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        return PilotLeader(start: move(start), pieces: pieces.map { Piece(control1: move($0.control1), control2: move($0.control2), end: move($0.end)) })
    }

    /// How long it is.
    var length: CGFloat {
        let points = points(step: 3)
        return zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// How much of it runs inside `area`.
    func length(inside area: CGRect) -> CGFloat {
        let points = points(step: 3)
        return zip(points, points.dropFirst()).reduce(0) { sum, pair in
            let middle = CGPoint(x: (pair.0.x + pair.1.x) / 2, y: (pair.0.y + pair.1.y) / 2)
            return area.contains(middle) ? sum + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y) : sum
        }
    }

    /// Whether it crosses `other` anywhere.
    func crosses(_ other: PilotLeader) -> Bool {
        PilotCalloutLayout.crosses(points(step: 6), other.points(step: 6))
    }
}

/// How much detail each part of the screen has, from a picture of it: near 0 for a plain area, near 1
/// for text, icons and pictures. For putting cards where they hide the least.
struct PilotBusyGrid: Sendable {
    /// The part of the screen it covers, in global points.
    let bounds: CGRect
    /// Points per cell, across and down.
    let cell: CGFloat
    let columns: Int
    let rows: Int
    let values: [Float]

    /// Measures `image`, a picture of `bounds`: how much the brightness changes from pixel to pixel in each cell.
    static func measure(_ image: CGImage, covering bounds: CGRect, cell: CGFloat = 16) -> PilotBusyGrid? {
        guard bounds.width >= cell, bounds.height >= cell else { return nil }
        let columns = Int((bounds.width / cell).rounded(.up)), rows = Int((bounds.height / cell).rounded(.up))
        let per = 6, width = columns * per, height = rows * per
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        // The cells may reach a little past the picture: it's drawn at the top left, at its own scale.
        let drawn = CGSize(width: CGFloat(width) * bounds.width / (CGFloat(columns) * cell), height: CGFloat(height) * bounds.height / (CGFloat(rows) * cell))
        context.draw(image, in: CGRect(x: 0, y: CGFloat(height) - drawn.height, width: drawn.width, height: drawn.height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height)
        var values = [Float](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                var total = 0
                for y in row * per..<(row + 1) * per {
                    for x in column * per..<(column + 1) * per {
                        let i = y * width + x, here = Int(pixels[i])
                        if x + 1 < width { total += abs(Int(pixels[i + 1]) - here) }
                        if y + 1 < height { total += abs(Int(pixels[i + width]) - here) }
                    }
                }
                values[row * columns + column] = min(1, Float(total) / Float(per * per) / 14)
            }
        }
        return PilotBusyGrid(bounds: bounds, cell: cell, columns: columns, rows: rows, values: values)
    }

    func value(at point: CGPoint) -> CGFloat {
        let column = Int((point.x - bounds.minX) / cell), row = Int((point.y - bounds.minY) / cell)
        guard column >= 0, row >= 0, column < columns, row < rows else { return 0 }
        return CGFloat(values[row * columns + column])
    }

    /// How busy `rect` is on average, 0 to 1.
    func cover(_ rect: CGRect) -> CGFloat {
        let area = rect.intersection(bounds)
        guard !area.isNull, area.width > 0, area.height > 0 else { return 0 }
        let first = (column: Int((area.minX - bounds.minX) / cell), row: Int((area.minY - bounds.minY) / cell))
        let last = (column: min(columns - 1, Int((area.maxX - bounds.minX - 0.01) / cell)), row: min(rows - 1, Int((area.maxY - bounds.minY - 0.01) / cell)))
        var sum: CGFloat = 0, weight: CGFloat = 0
        for row in max(0, first.row)...max(0, last.row) {
            for column in max(0, first.column)...max(0, last.column) {
                let box = CGRect(x: bounds.minX + CGFloat(column) * cell, y: bounds.minY + CGFloat(row) * cell, width: cell, height: cell).intersection(area)
                guard !box.isNull else { continue }
                let w = box.width * box.height
                sum += CGFloat(values[row * columns + column]) * w
                weight += w
            }
        }
        return weight > 0 ? sum / weight : 0
    }
}

/// Where callouts go when several are drawn together. Each card goes in the free margin nearest its thing,
/// beside, above or below its window. Along each side the cards keep the order of their things, each as
/// near level with its own as the others allow, so their lines don't cross. A line runs straight out of
/// its card to the window's edge, then curves in to the thing by the way that passes over the fewest
/// controls. Without room outside, a card goes inside the window, over the emptiest place near its thing.
enum PilotCalloutLayout {
    enum Side: String, CaseIterable, Sendable { case left, right, above, below, inside }

    struct Item: Sendable {
        var text: String
        var thing: CGRect
    }

    struct Surroundings: Sendable {
        /// The window the things are in.
        var window: CGRect
        /// Where cards may go: the display without its menu bar and Dock.
        var room: CGRect
        /// What's drawn already, not to be covered.
        var taken: [CGRect] = []
        /// The lines of callouts drawn already, not to be crossed.
        var leaders: [PilotLeader] = []
        /// What other callouts point at, not to be covered.
        var things: [CGRect] = []
        /// The controls in the window, for lines to go round.
        var controls: [CGRect] = []
        var busy: PilotBusyGrid?
    }

    struct Placed: Equatable, Sendable {
        var card: CGRect
        var leader: PilotLeader
        var side: Side
    }

    /// Widest a card gets beside a window, above or below it, and inside it.
    static let widest: CGFloat = 240, widestInRow: CGFloat = 200, narrowest: CGFloat = 120
    /// From a window's edge to the cards beside it, between cards, and from the edge of the room.
    static let standoff: CGFloat = 16, spacing: CGFloat = 10, margin: CGFloat = 10
    /// What a card inside the window costs over one beside it, in points of line inside the window.
    static let insideCost: CGFloat = 320

    static func size(_ text: String, maxWidth: CGFloat) -> CGSize {
        PilotMarkLayout.cardSize(text, fontSize: PilotMarkLayout.labelFont, maxWidth: maxWidth)
    }

    // MARK: Arranging

    /// Lays out every callout of a group at once. The result is in the order of `items`.
    static func arrange(_ items: [Item], in surroundings: Surroundings) -> [Placed] {
        guard !items.isEmpty else { return [] }
        let scene = Scene(surroundings, items: items)
        let room = scene.room, window = surroundings.window
        let depth: [Side: CGFloat] = [
            .left: window.minX - standoff - room.minX, .right: room.maxX - window.maxX - standoff,
            .above: window.minY - standoff - room.minY, .below: room.maxY - window.maxY - standoff
        ]
        // Each card's size on each side it fits on.
        var sizes: [[Side: CGSize]] = []
        for item in items {
            var fits: [Side: CGSize] = [:]
            for side in [Side.left, .right] {
                let room = depth[side] ?? 0
                guard room >= narrowest else { continue }
                let size = size(item.text, maxWidth: min(widest, room - 2))
                if size.width <= room, size.height <= 130 { fits[side] = size }
            }
            for side in [Side.above, .below] {
                let size = size(item.text, maxWidth: widestInRow)
                if size.height <= (depth[side] ?? 0) { fits[side] = size }
            }
            fits[.inside] = size(item.text, maxWidth: widest)
            sizes.append(fits)
        }
        // What each place would cost a card on its own, cheapest first.
        let options: [[(side: Side, cost: CGFloat)]] = items.indices.map { i in
            var list: [(side: Side, cost: CGFloat)] = []
            for side in [Side.left, .right, .above, .below] {
                guard let size = sizes[i][side] else { continue }
                let card = level(size, side: side, thing: items[i].thing, scene: scene, standoff: standoff)
                list.append((side, bestRoute(from: card, side: side, to: items[i].thing, scene: scene, cards: [], routed: []).cost))
            }
            if let spot = inside(sizes[i][.inside]!, for: i, scene: scene, cards: []) ?? inside(sizes[i][.inside]!, for: i, scene: scene, cards: [], strict: false) {
                list.append((.inside, spot.cost + insideCost))
            }
            return list.sorted { $0.cost < $1.cost }
        }
        // The cheapest place for each, unless its side is full: then whichever card loses least goes elsewhere.
        var choice = items.indices.map { _ in 0 }
        func chosen(_ i: Int) -> Side { choice[i] < options[i].count ? options[i][choice[i]].side : .inside }
        var cards: [Int: CGRect] = [:]
        var sideOf: [Int: Side] = [:]
        for _ in 0...(items.count * 5) {
            cards = [:]
            sideOf = [:]
            var full: Side?
            for side in [Side.left, .right, .above, .below] {
                let members = items.indices.filter { chosen($0) == side }
                guard !members.isEmpty else { continue }
                guard let packed = pack(members, side: side, sizes: sizes.map { $0[side] ?? .zero }, scene: scene, obstacles: scene.taken + Array(cards.values)) else {
                    full = side
                    break
                }
                for (i, card) in packed {
                    cards[i] = card
                    sideOf[i] = side
                }
            }
            guard let full else { break }
            let movable = items.indices.filter { chosen($0) == full && choice[$0] + 1 < options[$0].count }
            guard let moved = movable.min(by: { regret($0, options, choice) < regret($1, options, choice) }) else {
                // Nothing can go anywhere else: they go inside.
                for i in items.indices where chosen(i) == full { choice[i] = options[i].count }
                continue
            }
            choice[moved] += 1
        }
        // Where each line goes in from: the side of the window its card is on.
        var route: [Int: (side: Side, window: CGRect)] = [:]
        for (i, side) in sideOf { route[i] = (side, scene.window) }
        var leaders: [Int: PilotLeader] = [:]
        func routeLine(_ i: Int) {
            var through = scene
            through.window = route[i]!.window
            leaders[i] = bestRoute(from: cards[i]!, side: route[i]!.side, to: items[i].thing, scene: through,
                                   cards: Array(cards.values), routed: leaders.filter { $0.key != i }.map(\.value)).leader
        }
        for i in ordered(Array(cards.keys), sideOf: sideOf, things: scene.things) { routeLine(i) }
        // Inside the window: those that chose it, and any with nowhere else. Several going the same way from
        // things in a line, such as tabs, are spread in a row as cards beside a window are.
        let insiders = items.indices.filter { sideOf[$0] == nil }
        var alone: [Int: Side] = [:]
        for i in insiders {
            let size = sizes[i][.inside]!
            if let spot = inside(size, for: i, scene: scene, cards: Array(cards.values)) ?? inside(size, for: i, scene: scene, cards: Array(cards.values), strict: false) {
                alone[i] = way(of: spot.card, from: items[i].thing)
            }
        }
        let area = scene.window.intersection(scene.room).insetBy(dx: 6, dy: 6)
        for way in [Side.above, .below, .left, .right] {
            for line in lines(insiders.filter { alone[$0] == way }, way: way, things: scene.things) where line.count > 1 {
                var row = scene
                row.window = line.map { scene.things[$0] }.reduce(CGRect.null) { $0.union($1) }
                row.room = area
                guard let packed = pack(line, side: way, sizes: sizes.map { $0[.inside] ?? .zero }, scene: row, obstacles: scene.taken + Array(cards.values), standoff: 30) else { continue }
                let clear = packed.allSatisfy { i, card in
                    area.contains(card) && !scene.things.enumerated().contains { k, thing in (k == i || !isRegion(thing)) && card.insetBy(dx: -4, dy: -4).intersects(thing) }
                }
                guard clear else { continue }
                for (i, card) in packed {
                    cards[i] = card
                    sideOf[i] = .inside
                    route[i] = (way, row.window)
                }
                for i in line { routeLine(i) }
            }
        }
        for i in insiders where sideOf[i] == nil {
            let size = sizes[i][.inside]!, others = Array(cards.values), lines = Array(leaders.values)
            let spot = inside(size, for: i, scene: scene, cards: others, routed: lines) ?? inside(size, for: i, scene: scene, cards: others, routed: lines, strict: false)
            cards[i] = spot?.card ?? CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
            sideOf[i] = .inside
            route[i] = (.inside, scene.window)
            routeLine(i)
        }
        // The lines once more, each knowing all the others.
        let order = ordered(Array(items.indices), sideOf: sideOf, things: scene.things)
        for _ in 0..<2 {
            for i in order { routeLine(i) }
        }
        return items.indices.map { Placed(card: cards[$0]!, leader: leaders[$0]!, side: sideOf[$0]!) }
    }

    /// Side by side in order along each side, then those inside.
    private static func ordered(_ indices: [Int], sideOf: [Int: Side], things: [CGRect]) -> [Int] {
        let rank: [Side: Int] = [.right: 0, .left: 1, .below: 2, .above: 3, .inside: 4]
        return indices.sorted { a, b in
            let sa = sideOf[a] ?? .inside, sb = sideOf[b] ?? .inside
            if sa != sb { return rank[sa]! < rank[sb]! }
            return sa == .left || sa == .right ? things[a].midY < things[b].midY : things[a].midX < things[b].midX
        }
    }

    /// Which way `card` is from `thing`: straight above, below or beside it; `.inside` when it's off at a corner.
    static func way(of card: CGRect, from thing: CGRect) -> Side {
        let above = card.maxY <= thing.minY, below = card.minY >= thing.maxY, left = card.maxX <= thing.minX, right = card.minX >= thing.maxX
        switch (above || below, left || right) {
        case (true, false): return above ? .above : .below
        case (false, true): return left ? .left : .right
        default: return .inside
        }
    }

    /// Of `indices`, those whose things are in a line across `way` and near each other, in runs.
    static func lines(_ indices: [Int], way: Side, things: [CGRect]) -> [[Int]] {
        let across = way == .above || way == .below
        let sorted = indices.sorted { across ? things[$0].midX < things[$1].midX : things[$0].midY < things[$1].midY }
        var runs: [[Int]] = []
        for i in sorted {
            let b = things[i]
            if let k = runs.firstIndex(where: { run in
                let a = things[run.last!]
                return across ? abs(a.midY - b.midY) < 30 && b.minX - a.maxX < 320 : abs(a.midX - b.midX) < 30 && b.minY - a.maxY < 200
            }) {
                runs[k].append(i)
            } else {
                runs.append([i])
            }
        }
        return runs
    }

    /// Big enough both ways to be an area rather than a control: a line points into it, not at its edge.
    static func isRegion(_ thing: CGRect) -> Bool { min(thing.width, thing.height) >= 100 }

    private static func regret(_ i: Int, _ options: [[(side: Side, cost: CGFloat)]], _ choice: [Int]) -> CGFloat {
        options[i][choice[i] + 1].cost - options[i][choice[i]].cost
    }

    /// What the layout knows about the screen.
    struct Scene {
        var window: CGRect
        var room: CGRect
        var taken: [CGRect]
        var leaders: [PilotLeader]
        /// Every thing pointed at: these callouts' and others'.
        var things: [CGRect]
        var controls: [CGRect]
        var busy: PilotBusyGrid?

        init(_ s: Surroundings, items: [Item]) {
            window = s.window
            room = s.room.insetBy(dx: PilotCalloutLayout.margin, dy: PilotCalloutLayout.margin)
            taken = s.taken
            leaders = s.leaders
            things = items.map(\.thing) + s.things
            // Whole panels and the window itself are where controls are, not controls.
            let big = s.window.width * s.window.height * 0.2
            controls = s.controls.filter { $0.width * $0.height < big && $0.width >= 4 && $0.height >= 4 }
            busy = s.busy
        }
    }

    /// A card on `side` against the window, level with `thing` as far as the room allows.
    static func level(_ size: CGSize, side: Side, thing: CGRect, scene: Scene, standoff: CGFloat) -> CGRect {
        let room = scene.room, window = scene.window
        let y = min(max(thing.midY - size.height / 2, room.minY), room.maxY - size.height)
        let x = min(max(thing.midX - size.width / 2, room.minX), room.maxX - size.width)
        switch side {
        case .left: return CGRect(x: window.minX - standoff - size.width, y: y, width: size.width, height: size.height)
        case .right: return CGRect(x: window.maxX + standoff, y: y, width: size.width, height: size.height)
        case .above: return CGRect(x: x, y: window.minY - standoff - size.height, width: size.width, height: size.height)
        case .below, .inside: return CGRect(x: x, y: window.maxY + standoff, width: size.width, height: size.height)
        }
    }

    // MARK: Spreading the cards along a side

    /// One side's cards, spread along it in the order of their things, each as near level with its own as
    /// the others and `obstacles` allow. nil when they don't all fit.
    static func pack(_ members: [Int], side: Side, sizes: [CGSize], scene: Scene, obstacles: [CGRect], standoff: CGFloat = PilotCalloutLayout.standoff) -> [Int: CGRect]? {
        let vertical = side == .left || side == .right
        let things = scene.things, room = scene.room, window = scene.window
        let order = members.sorted { vertical ? things[$0].midY < things[$1].midY : things[$0].midX < things[$1].midX }
        let lengths = order.map { vertical ? sizes[$0].height : sizes[$0].width }
        let ideal = order.map { vertical ? things[$0].midY - sizes[$0].height / 2 : things[$0].midX - sizes[$0].width / 2 }
        let low = vertical ? room.minY : room.minX, high = vertical ? room.maxY : room.maxX
        guard var starts = spread(ideal, lengths: lengths, gap: spacing, from: low, to: high) else { return nil }
        // The strip the cards are in, and what's in the way along it.
        let across = order.map { vertical ? sizes[$0].width : sizes[$0].height }.max() ?? 0
        // Above or below, as far out as the cards may stand off.
        let reach = across + standoff + 90
        let strip: CGRect = switch side {
        case .left: CGRect(x: window.minX - standoff - across, y: room.minY, width: across, height: room.height)
        case .right: CGRect(x: window.maxX + standoff, y: room.minY, width: across, height: room.height)
        case .above: CGRect(x: room.minX, y: max(room.minY, window.minY - reach), width: room.width, height: max(0, window.minY - max(room.minY, window.minY - reach)))
        case .below, .inside: CGRect(x: room.minX, y: window.maxY, width: room.width, height: max(0, min(room.maxY, window.maxY + reach) - window.maxY))
        }
        let blocked = obstacles.filter { $0.intersects(strip) }.map { vertical ? ($0.minY - spacing)...($0.maxY + spacing) : ($0.minX - spacing)...($0.maxX + spacing) }
        if !blocked.isEmpty {
            func clash(_ start: CGFloat, _ length: CGFloat) -> ClosedRange<CGFloat>? { blocked.first { $0.lowerBound < start + length && $0.upperBound > start } }
            var end = -CGFloat.infinity
            for k in starts.indices {
                var start = max(starts[k], end + spacing)
                var tries = 0
                while let block = clash(start, lengths[k]), tries < 20 { start = block.upperBound; tries += 1 }
                starts[k] = start
                end = start + lengths[k]
            }
            if end > high {
                var next = CGFloat.infinity
                for k in starts.indices.reversed() {
                    var start = min(starts[k], min(high, next - spacing) - lengths[k])
                    var tries = 0
                    while let block = clash(start, lengths[k]), tries < 20 { start = block.lowerBound - lengths[k]; tries += 1 }
                    starts[k] = start
                    next = start
                }
            }
            for k in starts.indices {
                if starts[k] < low - 0.5 || starts[k] + lengths[k] > high + 0.5 || clash(starts[k], lengths[k]) != nil { return nil }
                if k > 0, starts[k] < starts[k - 1] + lengths[k - 1] + spacing - 0.5 { return nil }
            }
        }
        // Cards above or below stand off the window far enough for their lines to bend to their things.
        var away = standoff
        if !vertical {
            let jog = order.indices.map { k -> CGFloat in
                let thing = things[order[k]], anchor = min(max(thing.midX, starts[k] + 16), starts[k] + lengths[k] - 16)
                return abs(anchor - thing.midX)
            }.max() ?? 0
            let tallest = order.map { sizes[$0].height }.max() ?? 0
            let deepest = side == .below ? room.maxY - window.maxY - tallest : window.minY - room.minY - tallest
            away = max(standoff, min(jog * 0.8, deepest, 90))
        }
        var placed: [Int: CGRect] = [:]
        for (k, i) in order.enumerated() {
            let size = sizes[i]
            placed[i] = switch side {
            case .left: CGRect(x: window.minX - standoff - size.width, y: starts[k], width: size.width, height: size.height)
            case .right: CGRect(x: window.maxX + standoff, y: starts[k], width: size.width, height: size.height)
            case .above: CGRect(x: starts[k], y: window.minY - away - size.height, width: size.width, height: size.height)
            case .below, .inside: CGRect(x: starts[k], y: window.maxY + away, width: size.width, height: size.height)
            }
        }
        return placed
    }

    /// Where intervals of `lengths` start along a line, in this order, `gap` apart, between `from` and `to`,
    /// each as near its `ideal` start as the others allow (least squares). nil when they don't fit.
    static func spread(_ ideal: [CGFloat], lengths: [CGFloat], gap: CGFloat, from low: CGFloat, to high: CGFloat) -> [CGFloat]? {
        guard !ideal.isEmpty else { return [] }
        var offsets: [CGFloat] = [], sum: CGFloat = 0
        for length in lengths {
            offsets.append(sum)
            sum += length + gap
        }
        let total = sum - gap
        guard total <= high - low + 0.5 else { return nil }
        // Pool adjacent violators: the best order-keeping places for the starts less what comes before.
        var blocks: [(sum: CGFloat, count: Int)] = []
        for k in ideal.indices {
            blocks.append((ideal[k] - offsets[k], 1))
            while blocks.count > 1, blocks[blocks.count - 2].sum / CGFloat(blocks[blocks.count - 2].count) > blocks[blocks.count - 1].sum / CGFloat(blocks[blocks.count - 1].count) {
                let last = blocks.removeLast()
                blocks[blocks.count - 1].sum += last.sum
                blocks[blocks.count - 1].count += last.count
            }
        }
        var starts: [CGFloat] = []
        for block in blocks { starts += Array(repeating: block.sum / CGFloat(block.count), count: block.count) }
        let latest = high - total
        return starts.indices.map { min(max(starts[$0], low), latest) + offsets[$0] }
    }

    // MARK: Inside the window

    /// The emptiest place inside the window near thing `i` for a card of `size`: few controls, little detail,
    /// close by, covering no thing and no other card. `strict: false` lets it cover big things when nothing else fits.
    static func inside(_ size: CGSize, for i: Int, scene: Scene, cards: [CGRect], routed: [PilotLeader] = [], strict: Bool = true) -> (card: CGRect, cost: CGFloat)? {
        let thing = scene.things[i]
        let area = scene.window.intersection(scene.room).insetBy(dx: 6, dy: 6)
        guard !area.isNull, area.width >= size.width, area.height >= size.height else { return nil }
        var best: (card: CGRect, cost: CGFloat)?
        // Far enough off for the arrow to show.
        for distance: CGFloat in [28, 44, 64, 96, 140, 200, 280] {
            for dx: CGFloat in [-1, 0, 1] {
                for dy: CGFloat in [-1, 0, 1] where dx != 0 || dy != 0 {
                    for slide: CGFloat in (dx == 0 || dy == 0) ? [-0.4, 0, 0.4] : [0] {
                        let x = dx > 0 ? thing.maxX + distance : dx < 0 ? thing.minX - distance - size.width : thing.midX - size.width / 2 + slide * size.width
                        let down = max(26, distance * 0.6)
                        let y = dy > 0 ? thing.maxY + down : dy < 0 ? thing.minY - down - size.height : thing.midY - size.height / 2 + slide * size.height
                        let card = CGRect(x: x, y: y, width: size.width, height: size.height)
                        guard area.contains(card) else { continue }
                        var cost = distance * 0.8
                        if card.insetBy(dx: -6, dy: -6).intersects(thing) { continue }
                        var covers = false
                        for (k, other) in scene.things.enumerated() where k != i && card.insetBy(dx: -4, dy: -4).intersects(other) {
                            if strict || !isRegion(other) { covers = true; break }
                            cost += 900
                        }
                        if covers { continue }
                        if (cards + scene.taken).contains(where: { $0.insetBy(dx: -spacing, dy: -spacing).intersects(card) }) { continue }
                        cost += (scene.busy?.cover(card) ?? 0) * 300
                        for control in scene.controls where control.intersects(card) {
                            let shared = control.intersection(card)
                            cost += 90 * min(1, shared.width * shared.height / max(1, control.width * control.height))
                        }
                        let route = bestRoute(from: card, side: .inside, to: thing, scene: scene, cards: cards, routed: routed)
                        cost += route.cost
                        if best == nil || cost < best!.cost { best = (card, cost) }
                    }
                }
            }
        }
        return best
    }

    // MARK: Lines

    /// The best line from `card` on `side` to `thing`: of a few ways in, the one passing over the fewest
    /// controls and the least of the window.
    static func bestRoute(from card: CGRect, side: Side, to thing: CGRect, scene: Scene, cards: [CGRect], routed: [PilotLeader]) -> (leader: PilotLeader, cost: CGFloat) {
        var best: (leader: PilotLeader, cost: CGFloat)?
        for leader in routes(from: card, side: side, to: thing, window: scene.window) {
            let cost = cost(of: leader, card: card, thing: thing, scene: scene, cards: cards, routed: routed + scene.leaders)
            if best == nil || cost < best!.cost { best = (leader, cost) }
        }
        return best!
    }

    /// The ways a line can go from `card` to `thing`: out of the card straight towards the window, in at
    /// the window's edge, and curving in to the near side of the thing or round to the side of it either way.
    static func routes(from card: CGRect, side: Side, to thing: CGRect, window: CGRect) -> [PilotLeader] {
        if side == .inside { return insideRoutes(from: card, to: thing) }
        let vertical = side == .left || side == .right
        // In, towards the window, and along the edge.
        let inward: CGVector = switch side {
        case .left: CGVector(dx: 1, dy: 0)
        case .right: CGVector(dx: -1, dy: 0)
        case .above: CGVector(dx: 0, dy: 1)
        case .below, .inside: CGVector(dx: 0, dy: -1)
        }
        let face: CGFloat = switch side {
        case .left: card.maxX - 2
        case .right: card.minX + 2
        case .above: card.maxY - 2
        case .below, .inside: card.minY + 2
        }
        let edge: CGFloat = switch side {
        case .left: window.minX
        case .right: window.maxX
        case .above: window.minY
        case .below, .inside: window.maxY
        }
        func point(across: CGFloat, along: CGFloat) -> CGPoint { vertical ? CGPoint(x: across, y: along) : CGPoint(x: along, y: across) }
        let cardSpan = vertical ? span(card.minY, card.maxY, inset: 10) : span(card.minX, card.maxX, inset: 14)
        let windowSpan = vertical ? span(window.minY, window.maxY, inset: 8) : span(window.minX, window.maxX, inset: 8)
        let thingMiddle = vertical ? thing.midY : thing.midX
        // Where it leaves the card, and where it comes in at the window's edge.
        var pairs: [(out: CGFloat, in: CGFloat)] = []
        func add(_ out: CGFloat, _ entry: CGFloat) {
            let o = clamp(out, cardSpan), e = clamp(entry, windowSpan)
            if !pairs.contains(where: { abs($0.out - o) < 1 && abs($0.in - e) < 1 }) { pairs.append((o, e)) }
        }
        let level = clamp(thingMiddle, cardSpan)
        for offset: CGFloat in [0, -18, 18, -36, 36] { add(level + offset, level + offset) }
        add(cardSpan.lowerBound, cardSpan.lowerBound)
        add(cardSpan.upperBound, cardSpan.upperBound)
        if !vertical {
            // Above or below, it may bend outside the window to come in level with its thing.
            add(level, thingMiddle)
            add(level, (level + thingMiddle) / 2)
        }
        var leaders: [PilotLeader] = []
        for pair in pairs {
            let start = point(across: face, along: pair.out), entry = point(across: edge, along: pair.in)
            for approach in approaches(to: thing, inward: inward, entry: entry, vertical: vertical) {
                var pieces: [PilotLeader.Piece] = []
                var from = start
                let ahead = (approach.tip.x - entry.x) * inward.dx + (approach.tip.y - entry.y) * inward.dy
                if ahead > 6 {
                    // Out to the window's edge first.
                    pieces.append(bend(from: start, to: entry, along: inward))
                    from = entry
                }
                pieces.append(curve(from: from, leaving: inward, to: approach.tip, arriving: approach.direction))
                leaders.append(PilotLeader(start: start, pieces: pieces))
            }
        }
        return leaders
    }

    /// Lines from a card inside the window to its thing nearby.
    static func insideRoutes(from card: CGRect, to thing: CGRect) -> [PilotLeader] {
        // Across the widest gap between them.
        let gaps: [(CGVector, CGFloat)] = [
            (CGVector(dx: 1, dy: 0), thing.minX - card.maxX), (CGVector(dx: -1, dy: 0), card.minX - thing.maxX),
            (CGVector(dx: 0, dy: 1), thing.minY - card.maxY), (CGVector(dx: 0, dy: -1), card.minY - thing.maxY)
        ]
        let (way, _) = gaps.max { $0.1 < $1.1 }!
        let vertical = way.dx == 0
        let start: CGPoint, out = vertical ? clamp(thing.midX, span(card.minX, card.maxX, inset: 14)) : clamp(thing.midY, span(card.minY, card.maxY, inset: 10))
        if vertical {
            start = CGPoint(x: out, y: way.dy > 0 ? card.maxY - 2 : card.minY + 2)
        } else {
            start = CGPoint(x: way.dx > 0 ? card.maxX - 2 : card.minX + 2, y: out)
        }
        return approaches(to: thing, inward: way, entry: start, vertical: !vertical).map { approach in
            PilotLeader(start: start, pieces: [curve(from: start, leaving: way, to: approach.tip, arriving: approach.direction)])
        }
    }

    /// Where a line can end at `thing`, and which way it's going there: on the side facing it, or round on
    /// either side. Just short of a small thing; a little way into a big one, so it points into it.
    static func approaches(to thing: CGRect, inward: CGVector, entry: CGPoint, vertical: Bool) -> [(tip: CGPoint, direction: CGVector)] {
        var out: [(tip: CGPoint, direction: CGVector)] = []
        // `vertical`: the line comes in from the left or right.
        func tip(side direction: CGVector, along: CGFloat) -> CGPoint {
            let depth = direction.dx != 0 ? thing.width : thing.height
            let into = isRegion(thing) ? min(28, depth * 0.12) : -3
            if direction.dx > 0 { return CGPoint(x: thing.minX + into, y: along) }
            if direction.dx < 0 { return CGPoint(x: thing.maxX - into, y: along) }
            if direction.dy > 0 { return CGPoint(x: along, y: thing.minY + into) }
            return CGPoint(x: along, y: thing.maxY - into)
        }
        func range(_ low: CGFloat, _ high: CGFloat) -> ClosedRange<CGFloat> {
            let middle = (low + high) / 2, slack = max(0, (high - low) / 2 - 20)
            return (middle - slack)...(middle + slack)
        }
        if vertical {
            let span = range(thing.minY, thing.maxY)
            out.append((tip(side: inward, along: clamp(entry.y, span)), inward))
            if clamp(entry.y, span) != (span.lowerBound + span.upperBound) / 2 { out.append((tip(side: inward, along: (span.lowerBound + span.upperBound) / 2), inward)) }
            let across = range(thing.minX, thing.maxX)
            let near = inward.dx < 0 ? across.upperBound : across.lowerBound
            out.append((tip(side: CGVector(dx: 0, dy: 1), along: near), CGVector(dx: 0, dy: 1)))
            out.append((tip(side: CGVector(dx: 0, dy: -1), along: near), CGVector(dx: 0, dy: -1)))
        } else {
            let span = range(thing.minX, thing.maxX)
            out.append((tip(side: inward, along: clamp(entry.x, span)), inward))
            if clamp(entry.x, span) != (span.lowerBound + span.upperBound) / 2 { out.append((tip(side: inward, along: (span.lowerBound + span.upperBound) / 2), inward)) }
            let across = range(thing.minY, thing.maxY)
            let near = inward.dy < 0 ? across.upperBound : across.lowerBound
            out.append((tip(side: CGVector(dx: 1, dy: 0), along: near), CGVector(dx: 1, dy: 0)))
            out.append((tip(side: CGVector(dx: -1, dy: 0), along: near), CGVector(dx: -1, dy: 0)))
        }
        return out
    }

    /// From `from` to `to`, both going `along`: straight when level, else a smooth S.
    static func bend(from: CGPoint, to: CGPoint, along: CGVector) -> PilotLeader.Piece {
        let ahead = (to.x - from.x) * along.dx + (to.y - from.y) * along.dy
        let sideways = hypot(to.x - from.x - ahead * along.dx, to.y - from.y - ahead * along.dy)
        if sideways < 0.5 { return PilotLeader.line(from: from, to: to) }
        let k = ahead / 2
        return .init(control1: CGPoint(x: from.x + along.dx * k, y: from.y + along.dy * k), control2: CGPoint(x: to.x - along.dx * k, y: to.y - along.dy * k), end: to)
    }

    /// From `from`, going `leaving`, to `to`, arriving going `arriving`.
    static func curve(from: CGPoint, leaving: CGVector, to: CGPoint, arriving: CGVector) -> PilotLeader.Piece {
        let dx = to.x - from.x, dy = to.y - from.y
        let ahead = dx * leaving.dx + dy * leaving.dy
        if leaving == arriving {
            let sideways = abs(dx * leaving.dy - dy * leaving.dx)
            if sideways < 0.5, ahead > 0 { return PilotLeader.line(from: from, to: to) }
            let k = max(ahead / 2, 16)
            return .init(control1: CGPoint(x: from.x + leaving.dx * k, y: from.y + leaving.dy * k), control2: CGPoint(x: to.x - arriving.dx * k, y: to.y - arriving.dy * k), end: to)
        }
        // Round a corner: on along the way it left, then in along the way it arrives.
        let along = dx * arriving.dx + dy * arriving.dy
        let k1 = max(ahead * 0.55, 18), k2 = max(along * 0.55, 22)
        return .init(control1: CGPoint(x: from.x + leaving.dx * k1, y: from.y + leaving.dy * k1), control2: CGPoint(x: to.x - arriving.dx * k2, y: to.y - arriving.dy * k2), end: to)
    }

    /// What a line costs: what of it is inside the window, the controls and things it passes over, and
    /// far more for crossing a card or another line.
    static func cost(of leader: PilotLeader, card: CGRect, thing: CGRect, scene: Scene, cards: [CGRect], routed: [PilotLeader]) -> CGFloat {
        let points = leader.points(step: 4)
        var inside: CGFloat = 0, total: CGFloat = 0, busy: CGFloat = 0, turning: CGFloat = 0
        var lastAngle: CGFloat?
        let window = scene.window.insetBy(dx: 1, dy: 1)
        for (a, b) in zip(points, points.dropFirst()) {
            let step = hypot(b.x - a.x, b.y - a.y)
            guard step > 0.01 else { continue }
            total += step
            let middle = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if window.contains(middle) {
                inside += step
                busy += (scene.busy?.value(at: middle) ?? 0) * step
            }
            let angle = atan2(b.y - a.y, b.x - a.x)
            if let lastAngle {
                var turn = abs(angle - lastAngle)
                if turn > .pi { turn = 2 * .pi - turn }
                turning += turn
            }
            lastAngle = angle
        }
        // A long way through the window is worse than its length says.
        var cost = inside + max(0, inside - 450) * 2 + total * 0.1 + busy * 0.5
        // A line that winds about looks lost.
        cost += max(0, turning * 180 / .pi - 100) * 3
        let box = bounds(of: points).insetBy(dx: -2, dy: -2)
        let body = points.dropLast(3)
        // Controls it passes over, other than its thing, what holds it and what's in it.
        let middle = CGPoint(x: thing.midX, y: thing.midY)
        for control in scene.controls where control.intersects(box) {
            if control.contains(middle) || thing.insetBy(dx: -2, dy: -2).contains(control) { continue }
            if body.contains(where: { control.contains($0) }) { cost += 45 }
        }
        // Other things: confusing over a small one; over a big area, it only costs its length there.
        for other in scene.things where other != thing && other.intersects(box) && !other.contains(middle) {
            let over = body.filter { other.insetBy(dx: 2, dy: 2).contains($0) }.count
            guard over > 0 else { continue }
            cost += isRegion(other) ? CGFloat(over) * 4 * 0.4 : 600
        }
        // Through its own thing to the far side of it.
        if !isRegion(thing), points.dropLast(3).contains(where: { thing.insetBy(dx: 3, dy: 3).contains($0) }) { cost += 400 }
        // Other cards, and back over its own.
        for other in cards + scene.taken where other != card && other.insetBy(dx: -3, dy: -3).intersects(box) {
            if points.contains(where: { other.insetBy(dx: -3, dy: -3).contains($0) }) { cost += 4000 }
        }
        if points.dropFirst(4).contains(where: { card.insetBy(dx: 3, dy: 3).contains($0) }) { cost += 2000 }
        // Other lines.
        let coarse = leader.points(step: 6)
        for other in routed where crosses(coarse, other.points(step: 6)) { cost += 4000 }
        return cost
    }

    // MARK: Geometry

    /// From `low` to `high` less `inset` at each end, or just the middle when there isn't that much. Something
    /// that's in no window (a menu bar item, the Dock) counts as its own, and can be smaller than the insets:
    /// a range from high to low crashed Skyfall (24 December 2026).
    static func span(_ low: CGFloat, _ high: CGFloat, inset: CGFloat) -> ClosedRange<CGFloat> {
        let middle = (low + high) / 2
        return high - low > inset * 2 ? (low + inset)...(high - inset) : middle...middle
    }

    static func clamp(_ value: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(value, range.lowerBound), range.upperBound)
    }

    static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Whether two lines given by their points cross.
    static func crosses(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        guard a.count > 1, b.count > 1, bounds(of: a).insetBy(dx: -1, dy: -1).intersects(bounds(of: b)) else { return false }
        // b in runs of 8 segments, each with its own box, so most of it is skipped at once.
        var runs: [(box: CGRect, range: Range<Int>)] = []
        var k = 0
        while k < b.count - 1 {
            let end = min(b.count - 1, k + 8)
            runs.append((bounds(of: Array(b[k...end])).insetBy(dx: -0.5, dy: -0.5), k..<end))
            k = end
        }
        for i in 0..<(a.count - 1) {
            let p = a[i], q = a[i + 1]
            let box = CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(q.x - p.x), height: abs(q.y - p.y))
            for run in runs where run.box.intersects(box) {
                for j in run.range where segmentsCross(p, q, b[j], b[j + 1]) { return true }
            }
        }
        return false
    }

    static func segmentsCross(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ p4: CGPoint) -> Bool {
        func side(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat { (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }
        let d1 = side(p3, p4, p1), d2 = side(p3, p4, p2), d3 = side(p1, p2, p3), d4 = side(p1, p2, p4)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }
}

/// What callouts are laid out around: the controls of the window in front, and how busy the screen looks.
struct PilotCalloutSight: Sendable {
    var controls: [CGRect] = []
    var busy: PilotBusyGrid?
}

/// The callouts of one reply. They're laid out together once the reply goes on to something else and
/// their things are found, so the cards can be spread around the window in order.
@MainActor
final class PilotCalloutBatch {
    struct Member {
        let number: Int
        let mark: PilotAnnotation
        let text: String
        let about: String
        let started: Date
        /// Finds what it points at; nil when that isn't on the screen.
        let found: Task<CGRect?, Never>
    }

    private(set) var members: [Member] = []
    private(set) var isClosed = false
    private(set) var lastAdded = Date()
    private var lookedFor: Set<Int> = []
    private var things: [Int: CGRect] = [:]
    private var dropped: Set<Int> = []
    private var dropsAll = false
    /// Lays them out, once the batch is closed.
    var layout: Task<Void, Never>?

    func add(_ member: Member) {
        members.append(member)
        lastAdded = Date()
    }

    /// No more are coming.
    func close() { isClosed = true }

    func found(_ number: Int, _ thing: CGRect?) {
        lookedFor.insert(number)
        things[number] = thing
    }

    func isLookedFor(_ number: Int) -> Bool { lookedFor.contains(number) }
    var allLookedFor: Bool { members.allSatisfy { lookedFor.contains($0.number) } }
    func thing(_ number: Int) -> CGRect? { things[number] }

    /// Those numbered aren't to be drawn after all; all of them when `numbers` is empty.
    func drop(_ numbers: [Int]) {
        if numbers.isEmpty { dropsAll = true } else { dropped.formUnion(numbers) }
    }

    func isDropped(_ number: Int) -> Bool { dropsAll || dropped.contains(number) }
}
