import AppKit
import SwiftUI
import XCTest
@testable import Skyfall

/// Callouts laid out together around a big video editor's window, with made-up geometry: cards in the
/// margins nearest their things, in order, lines that don't cross and go round the controls. Pictures of
/// the layouts on request: `TEST_RUNNER_SKYFALL_CALLOUT_PICTURES=<folder to write to>`.
@MainActor
final class PilotCalloutLayoutTests: XCTestCase {
    /// A 2240 × 1260 display with a menu bar and the Dock on the right, and a window from (110, 40) to (1730, 1010).
    func testTenCalloutsAroundAWindowKeepClearOfEachOther() throws {
        let scene = Editor(display: CGRect(x: 0, y: 0, width: 2240, height: 1260), room: CGRect(x: 0, y: 33, width: 2160, height: 1227),
                           window: CGRect(x: 110, y: 40, width: 1620, height: 970))
        let placed = scene.arrange()
        try check(placed, in: scene, insideLimit: 520)
        // The page tabs' cards are under the window, in the tabs' order, each close to under its own tab.
        let tabs = scene.items.indices.filter { scene.items[$0].isTab }
        for i in tabs {
            XCTAssertEqual(placed[i].side, .below, scene.items[i].text)
            XCTAssertGreaterThanOrEqual(placed[i].card.minY, scene.window.maxY, scene.items[i].text)
            XCTAssertLessThan(abs(placed[i].card.midX - scene.items[i].thing.midX), 260, scene.items[i].text)
        }
        XCTAssertEqual(tabs.sorted { placed[$0].card.midX < placed[$1].card.midX }, tabs.sorted { scene.items[$0].thing.midX < scene.items[$1].thing.midX })
        // Nothing is crammed into the narrow strip on the left, and most go outside the window.
        XCTAssertFalse(placed.contains { $0.side == .left })
        XCTAssertGreaterThanOrEqual(placed.filter { $0.side != .inside }.count, 8)
    }

    /// The window and things as they were on the screen when the labels bunched up (19 December 2026).
    func testTheSessionsWindowGetsItsCardsInTheMarginsAndUnderTheTabs() throws {
        let scene = Editor(display: CGRect(x: 0, y: 0, width: 2240, height: 1260), room: CGRect(x: 0, y: 33, width: 2150, height: 1227),
                           window: CGRect(x: 243, y: 73, width: 1700, height: 1065))
        let placed = scene.arrange()
        try check(placed, in: scene, insideLimit: 520)
        for i in scene.items.indices where scene.items[i].isTab {
            XCTAssertGreaterThanOrEqual(placed[i].card.minY, scene.window.maxY, scene.items[i].text)
        }
    }

    /// A window filling the whole display: there's no room outside, so every card goes inside, near its
    /// thing, over the emptiest place, with a short line.
    func testAWindowFillingTheDisplayGetsItsCardsInside() throws {
        let display = CGRect(x: 0, y: 0, width: 2240, height: 1260)
        let scene = Editor(display: display, room: display, window: display)
        let placed = scene.arrange()
        try check(placed, in: scene, insideLimit: 360, mayCoverRegions: true)
        XCTAssertTrue(placed.allSatisfy { $0.side == .inside })
    }

    /// The callouts of a second reply keep clear of those of the first, still on the screen.
    func testCalloutsOfALaterReplyKeepClearOfEarlierOnes() throws {
        let scene = Editor(display: CGRect(x: 0, y: 0, width: 2240, height: 1260), room: CGRect(x: 0, y: 33, width: 2160, height: 1227),
                           window: CGRect(x: 110, y: 40, width: 1620, height: 970))
        let first = ["Media Pool", "Timeline", "Cut"], firstItems = scene.items.indices.filter { first.contains(scene.items[$0].name) }
        let before = scene.arrange(firstItems)
        let rest = scene.items.indices.filter { !first.contains(scene.items[$0].name) }
        let after = scene.arrange(rest, taken: before.map { $0.card.insetBy(dx: -6, dy: -6) }, leaders: before.map(\.leader), things: firstItems.map { scene.items[$0].thing })
        var all = [Int: PilotCalloutLayout.Placed]()
        for (i, p) in zip(firstItems, before) { all[i] = p }
        for (i, p) in zip(rest, after) { all[i] = p }
        try check(scene.items.indices.map { all[$0]! }, in: scene, insideLimit: 520)
    }

    /// Something in no window, such as a menu bar item, is laid out as its own window, however small (a crash
    /// on 24 December 2026). Every size and place, one at a time and several together.
    func testTinyThingsInNoWindowAreLaidOut() {
        let room = CGRect(x: 0, y: 33, width: 2160, height: 1227)
        for size in [CGSize(width: 0, height: 0), CGSize(width: 1, height: 1), CGSize(width: 12, height: 12), CGSize(width: 15.9, height: 300), CGSize(width: 300, height: 10), CGSize(width: 16, height: 16)] {
            for origin in [CGPoint(x: 1900, y: 5), CGPoint(x: 1000, y: 600), CGPoint(x: 2150, y: 1240), CGPoint(x: 0, y: 40)] {
                let thing = CGRect(origin: origin, size: size)
                for count in 1...3 {
                    let items = (0..<count).map { PilotCalloutLayout.Item(text: "Thing \($0)", thing: thing) }
                    let placed = PilotCalloutLayout.arrange(items, in: .init(window: thing, room: room))
                    XCTAssertEqual(placed.count, count)
                    // Beside the thing, which is the way that crashed.
                    if origin.x == 1000 { XCTAssertTrue(placed.contains { $0.side != .inside }) }
                    XCTAssertTrue(placed.allSatisfy { $0.card.width > 0 && $0.card.minX.isFinite && $0.card.minY.isFinite && !$0.leader.pieces.isEmpty })
                }
            }
        }
    }

    func testSpreadKeepsOrderAndStaysAsNearAsItCan() throws {
        // Three things close together: their cards spread about their middle, in order.
        let starts = try XCTUnwrap(PilotCalloutLayout.spread([100, 105, 110], lengths: [40, 40, 40], gap: 10, from: 0, to: 1000))
        XCTAssertEqual(starts[0], 55, accuracy: 0.01)
        XCTAssertEqual(starts[1], 105, accuracy: 0.01)
        XCTAssertEqual(starts[2], 155, accuracy: 0.01)
        // Against an end, they stay inside it.
        let low = try XCTUnwrap(PilotCalloutLayout.spread([0, 5], lengths: [40, 40], gap: 10, from: 20, to: 1000))
        XCTAssertEqual(low, [20, 70])
        // Too many to fit.
        XCTAssertNil(PilotCalloutLayout.spread([0, 0, 0], lengths: [400, 400, 400], gap: 10, from: 0, to: 1000))
    }

    func testBusyGridTellsTextFromPlainSpace() throws {
        let picture = try render(Plain(size: CGSize(width: 400, height: 200)), size: CGSize(width: 400, height: 200))
        let grid = try XCTUnwrap(PilotBusyGrid.measure(picture, covering: CGRect(x: 0, y: 0, width: 400, height: 200)))
        XCTAssertLessThan(grid.cover(CGRect(x: 220, y: 20, width: 160, height: 160)), 0.05, "the plain half")
        XCTAssertGreaterThan(grid.cover(CGRect(x: 20, y: 20, width: 160, height: 160)), 0.3, "the half with words")
    }

    func testDrawsTheLayoutsWhenAsked() throws {
        guard let folder = ProcessInfo.processInfo.environment["SKYFALL_CALLOUT_PICTURES"] else { throw XCTSkip("only on request") }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let display = CGRect(x: 0, y: 0, width: 2240, height: 1260)
        let scenes: [(String, Editor)] = [
            ("around-the-window", Editor(display: display, room: CGRect(x: 0, y: 33, width: 2160, height: 1227), window: CGRect(x: 110, y: 40, width: 1620, height: 970))),
            ("as-in-the-session", Editor(display: display, room: CGRect(x: 0, y: 33, width: 2150, height: 1227), window: CGRect(x: 243, y: 73, width: 1700, height: 1065))),
            ("filling-the-display", Editor(display: display, room: display, window: display))
        ]
        for (name, scene) in scenes {
            let placed = scene.arrange()
            try write(scene, placed, to: out.appendingPathComponent("callouts-\(name).png"))
            // A close look at the bottom right, where most of the lines are.
            try write(scene, placed, to: out.appendingPathComponent("callouts-\(name)-close.png"), crop: CGRect(x: 760, y: 300, width: 1480, height: 960), scale: 2)
        }
        // Two replies, one after the other.
        let scene = scenes[0].1
        let first = ["Media Pool", "Timeline", "Cut"], firstItems = scene.items.indices.filter { first.contains(scene.items[$0].name) }
        let before = scene.arrange(firstItems)
        let rest = scene.items.indices.filter { !first.contains(scene.items[$0].name) }
        let after = scene.arrange(rest, taken: before.map { $0.card.insetBy(dx: -6, dy: -6) }, leaders: before.map(\.leader), things: firstItems.map { scene.items[$0].thing })
        try write(scene, before + after, items: firstItems + rest, to: out.appendingPathComponent("callouts-two-replies.png"))
    }

    // MARK: Checks

    private func check(_ placed: [PilotCalloutLayout.Placed], in scene: Editor, insideLimit: CGFloat, mayCoverRegions: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(placed.count, scene.items.count, file: file, line: line)
        for (i, p) in placed.enumerated() {
            let item = scene.items[i]
            XCTAssertTrue(scene.display.contains(p.card), "\(item.name)'s card leaves the display: \(p.card)", file: file, line: line)
            XCTAssertTrue(item.thing.insetBy(dx: -12, dy: -12).contains(p.leader.tip), "\(item.name)'s line ends at \(p.leader.tip), not at \(item.thing)", file: file, line: line)
            let inside = p.leader.length(inside: scene.window.insetBy(dx: 1, dy: 1))
            XCTAssertLessThan(inside, insideLimit, "\(item.name)'s line runs \(Int(inside)) inside the window", file: file, line: line)
            for (k, other) in scene.items.enumerated() where p.card.intersects(other.thing) {
                let region = PilotCalloutLayout.isRegion(other.thing)
                XCTAssertTrue(mayCoverRegions && region && k != i, "\(item.name)'s card covers \(other.name)", file: file, line: line)
            }
            for (k, q) in placed.enumerated() where k > i {
                XCTAssertFalse(p.card.intersects(q.card), "\(item.name)'s and \(scene.items[k].name)'s cards overlap", file: file, line: line)
                XCTAssertFalse(p.leader.crosses(q.leader), "\(item.name)'s and \(scene.items[k].name)'s lines cross", file: file, line: line)
            }
            // No line runs over another card.
            for (k, q) in placed.enumerated() where k != i {
                XCTAssertFalse(p.leader.points(step: 3).contains { q.card.insetBy(dx: 1, dy: 1).contains($0) }, "\(item.name)'s line runs over \(scene.items[k].name)'s card", file: file, line: line)
            }
        }
    }

    // MARK: Pictures

    private func write(_ scene: Editor, _ placed: [PilotCalloutLayout.Placed], items: [Int]? = nil, to url: URL, crop: CGRect? = nil, scale: CGFloat = 1) throws {
        let model = PilotOverlayModel()
        model.displayBounds = scene.display
        model.showsOwnCursor = false
        let indices = items ?? Array(scene.items.indices)
        model.drawings = zip(indices, placed).enumerated().map { number, entry in
            var drawing = PilotOverlayModel.Drawing(shape: .card(entry.1.card), label: scene.items[entry.0].text, start: .distantPast, number: number + 1, ink: .white, about: scene.items[entry.0].name, kind: .callout)
            drawing.leader = entry.1.leader
            drawing.thing = scene.items[entry.0].thing
            return drawing
        }
        var image = try render(ZStack(alignment: .topLeading) {
            EditorPicture(scene: scene)
            PilotOverlayView(model: model)
        }, size: scene.display.size, scale: scale)
        if let crop {
            image = try XCTUnwrap(image.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)))
        }
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    private func render(_ view: some View, size: CGSize, scale: CGFloat = 1) throws -> CGImage {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = scale
        return try XCTUnwrap(renderer.cgImage)
    }
}

// MARK: - A made-up video editor

/// A window laid out like a big video editor's: a media pool, a viewer, transport controls, a timeline
/// and page tabs along the bottom. Places are given as on a 971 × 608 screenshot of the window, whose
/// top left was at (139, 42), and stretched to fit `window`.
@MainActor
private struct Editor {
    struct Thing {
        var name: String
        var text: String
        var thing: CGRect
        var isTab = false
    }

    let display: CGRect, room: CGRect, window: CGRect
    var items: [Thing] = []
    var controls: [CGRect] = []
    var panels: [(rect: CGRect, shade: Double)] = []
    /// Lines of words, drawn as light bars.
    var words: [CGRect] = []

    init(display: CGRect, room: CGRect, window: CGRect) {
        self.display = display
        self.room = room
        self.window = window
        func at(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> CGRect {
            let sx = window.width / 971, sy = window.height / 608
            return CGRect(x: window.minX + (x0 - 139) * sx, y: window.minY + (y0 - 42) * sy, width: (x1 - x0) * sx, height: (y1 - y0) * sy)
        }
        panels = [
            (at(139, 80, 588, 270), 0.16), (at(590, 80, 1071, 270), 0.06), (at(1072, 62, 1110, 292), 0.12),
            (at(139, 270, 1110, 295), 0.14), (at(139, 295, 272, 622), 0.13), (at(272, 295, 1110, 347), 0.1), (at(272, 347, 1110, 622), 0.09),
            (at(139, 622, 1110, 650), 0.13)
        ]
        // Buttons along the top, the second toolbar, the transport bar, the timeline's headers and the tab bar.
        for x: CGFloat in [195, 263, 322, 390, 440, 493] { controls.append(at(x, 46, x + 48, 58)) }
        for x: CGFloat in [863, 934, 1003] { controls.append(at(x, 46, x + 46, 58)) }
        for x: CGFloat in [143, 160, 180, 198, 215, 232, 255, 272, 291, 308, 500, 520, 537, 555, 577, 597, 613, 630, 650, 955, 975, 995, 1020, 1040, 1060, 1090] {
            controls.append(at(x, 65, x + 11, 77))
        }
        controls.append(at(885, 66, 942, 76))
        for x: CGFloat in [150, 175, 297, 320, 345, 370, 393, 418, 515, 540, 565] { controls.append(at(x, 277, x + 12, 289)) }
        for x: CGFloat in [600, 627, 652, 678, 704, 769, 791, 811, 858, 882, 930, 953, 1088] { controls.append(at(x, 276, x + 14, 290)) }
        controls.append(at(978, 277, 1056, 289))
        for y: CGFloat in [83, 105, 128, 150, 172, 195, 208, 230, 245, 255] { controls.append(at(1078, y, 1088, y + 5)) }
        for x: CGFloat in [150, 190, 228] { controls.append(at(x, 315, x + 14, 326)) }
        for x: CGFloat in [150, 176, 200, 225, 247] { controls.append(at(x, 353, x + 12, 363)) }
        for x: CGFloat in [408, 467, 640, 1057, 1085] { controls.append(at(x, 627, x + 22, 646)) }
        controls.append(at(165, 631, 248, 641))
        words = [at(600, 47, 650, 57), at(145, 85, 166, 92), at(277, 204, 450, 212)]
        for x: CGFloat in [282, 420, 556, 692, 830, 968] { words.append(at(x, 300, x + 32, 305)) }
        for x: CGFloat in [320, 508, 695, 882, 1068] { words.append(at(x, 355, x + 32, 360)) }
        items = [
            Thing(name: "Media Pool", text: "Media Pool: your clips live here. Import footage to start.", thing: at(265, 167, 450, 185)),
            Thing(name: "Viewer", text: "Viewer: shows the frame under the playhead.", thing: at(590, 80, 1071, 270)),
            Thing(name: "Play", text: "Transport controls: play, stop, step and loop.", thing: at(832, 277, 846, 290)),
            Thing(name: "Inspector", text: "Inspector: change the selected clip's settings.", thing: at(1050, 45, 1103, 59)),
            Thing(name: "Timeline", text: "Timeline: drag clips here and arrange your edit.", thing: at(272, 347, 1110, 622)),
            Thing(name: "Cut", text: "Cut page: quick edits for simple projects.", thing: at(525, 626, 549, 647), isTab: true),
            Thing(name: "Edit", text: "Edit page: a fuller set of editing tools.", thing: at(584, 626, 607, 647), isTab: true),
            Thing(name: "Color", text: "Color page: grade the look of each shot.", thing: at(700, 626, 722, 647), isTab: true),
            Thing(name: "Fairlight", text: "Fairlight page: mix and clean up the sound.", thing: at(755, 626, 786, 647), isTab: true),
            Thing(name: "Deliver", text: "Deliver page: export the finished video.", thing: at(815, 626, 842, 647), isTab: true)
        ]
        // The things are controls too, as the app would list them.
        controls += items.filter { $0.thing.width < 200 }.map(\.thing)
        busy = nil
        busy = measureBusy()
    }

    var busy: PilotBusyGrid?

    private func measureBusy() -> PilotBusyGrid? {
        let renderer = ImageRenderer(content: EditorPicture(scene: self).frame(width: display.width, height: display.height))
        renderer.scale = 1
        return renderer.cgImage.flatMap { PilotBusyGrid.measure($0, covering: display) }
    }

    func arrange(_ which: [Int]? = nil, taken: [CGRect] = [], leaders: [PilotLeader] = [], things: [CGRect] = []) -> [PilotCalloutLayout.Placed] {
        let chosen = which ?? Array(items.indices)
        let surroundings = PilotCalloutLayout.Surroundings(window: window, room: room, taken: taken, leaders: leaders, things: things, controls: controls, busy: busy)
        return PilotCalloutLayout.arrange(chosen.map { .init(text: items[$0].text, thing: items[$0].thing) }, in: surroundings)
    }
}

/// The made-up editor drawn plainly: a grey desktop, a menu bar, the Dock, a dark window, its panels, and
/// its controls as grey boxes.
private struct EditorPicture: View {
    let scene: Editor

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.58)))
            if scene.room.minY > scene.display.minY {
                context.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: scene.room.minY - scene.display.minY)), with: .color(Color(white: 0.8)))
            }
            if scene.room.maxX < scene.display.maxX {
                let dock = CGRect(x: scene.room.maxX - scene.display.minX + 6, y: size.height * 0.27, width: scene.display.maxX - scene.room.maxX - 12, height: size.height * 0.48)
                context.fill(Path(roundedRect: dock, cornerRadius: 18), with: .color(Color(white: 0.72)))
            }
            let window = scene.window.offsetBy(dx: -scene.display.minX, dy: -scene.display.minY)
            context.fill(Path(roundedRect: window, cornerRadius: scene.window == scene.display ? 0 : 12), with: .color(Color(white: 0.11)))
            for panel in scene.panels { context.fill(Path(panel.rect), with: .color(Color(white: panel.shade))) }
            for control in scene.controls { context.fill(Path(roundedRect: control, cornerRadius: 3), with: .color(Color(white: 0.4))) }
            for line in scene.words { context.fill(Path(roundedRect: line, cornerRadius: 2), with: .color(Color(white: 0.3))) }
            let media = scene.items[0].thing
            context.fill(Path(roundedRect: media, cornerRadius: 3), with: .color(Color(white: 0.3)))
        }
    }
}

/// Half words, half nothing.
private struct Plain: View {
    let size: CGSize

    var body: some View {
        Canvas { context, _ in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.12)))
            for row in 0..<9 {
                context.draw(Text("The quick brown fox jumps").font(.system(size: 13)).foregroundStyle(.white), at: CGPoint(x: 20, y: 24 + CGFloat(row) * 18), anchor: .leading)
            }
        }
    }
}
