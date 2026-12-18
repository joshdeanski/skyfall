import XCTest
@testable import Skyfall

/// Drawing over the screen to show and explain things.
final class PilotMarksTests: XCTestCase {
    private func read(_ name: String, _ input: String) -> Result<PilotClaudeAction, PilotClaudeAction.Unreadable> {
        PilotClaudeAction.read(APIToolCall(id: "1", name: name, arguments: input))
    }

    func testDrawingsAreReadFromClaude() throws {
        XCTAssertEqual(try read("draw", #"{"shape": "ring", "what": "the Wi-Fi switch"}"#).get(),
                       .run(.mark(PilotAnnotation(kind: .ring, what: "the Wi-Fi switch", ink: .yellow)), modifiers: []))
        XCTAssertEqual(try read("draw", #"{"shape": "note", "what": "the bold button", "text": "Bold: cmd+B", "colour": "green"}"#).get(),
                       .run(.mark(PilotAnnotation(kind: .note, what: "the bold button", text: "Bold: cmd+B", ink: .green)), modifiers: []))
        XCTAssertEqual(try read("draw", #"{"shape": "list", "text": "Steps", "items": ["Open it", "Pick a size"], "ticked": [0], "replaces": 3}"#).get(),
                       .run(.mark(PilotAnnotation(kind: .list, text: "Steps", items: ["Open it", "Pick a size"], ticked: [0], ink: .white, replaces: 3)), modifiers: []))
        XCTAssertEqual(try read("draw", #"{"shape": "line", "from": [10, 20], "to": [300, 20], "colour": "red"}"#).get(),
                       .run(.mark(PilotAnnotation(kind: .line, from: CGPoint(x: 10, y: 20), to: CGPoint(x: 300, y: 20), ink: .red)), modifiers: []))
        XCTAssertEqual(try read("erase", #"{"which": [2, 3]}"#).get(), .run(.erase([2, 3]), modifiers: []))
        XCTAssertEqual(try read("erase", "{}").get(), .run(.erase([]), modifiers: []))
        // What can't be drawn is said straight away.
        for bad in [#"{"shape": "ring"}"#, #"{"shape": "note", "what": "it"}"#, #"{"shape": "list", "text": "Steps"}"#, #"{"shape": "line", "from": [1, 2]}"#, #"{"shape": "star", "what": "it"}"#] {
            guard case .failure = read("draw", bad) else { return XCTFail(bad) }
        }
    }

    func testARingGoesRoundTheThingAndCardsGoBesideIt() {
        let button = CGRect(x: 100, y: 100, width: 30, height: 20)
        let ring = PilotMarkLayout.ring(around: button)
        XCTAssertTrue(ring.contains(button))
        XCTAssertLessThan(ring.width * ring.height, 12 * button.width * button.height, "round it, not round the whole window")
        let display = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let size = CGSize(width: 200, height: 60)
        let note = PilotMarkLayout.place(size, beside: button, on: display, avoiding: [])
        XCTAssertEqual(note.minX, button.maxX + PilotMarkLayout.gap, accuracy: 0.5)
        XCTAssertFalse(note.intersects(button))
        // Something drawn there already: it goes elsewhere.
        let other = PilotMarkLayout.place(size, beside: button, on: display, avoiding: [note])
        XCTAssertFalse(other.intersects(note))
        XCTAssertFalse(other.intersects(button))
        // At the right edge, it goes to the left.
        let edge = CGRect(x: 950, y: 300, width: 40, height: 20)
        XCTAssertLessThan(PilotMarkLayout.place(size, beside: edge, on: display, avoiding: []).maxX, edge.minX)
    }

    func testAnArrowStopsJustShortOfTheThing() {
        let thing = CGRect(x: 400, y: 300, width: 80, height: 40)
        let from = CGPoint(x: 200, y: 300)
        let tip = PilotMarkLayout.tip(from: from, to: thing)
        XCTAssertLessThan(tip.x, thing.minX + 1)
        XCTAssertGreaterThan(tip.x, thing.minX - 12)
        let start = PilotMarkLayout.start(towards: thing, on: CGRect(x: 0, y: 0, width: 1000, height: 700))
        XCTAssertFalse(thing.contains(start))
    }

    func testClaudeIsToldWhatsDrawn() {
        let drawn = [PilotDrawn(number: 1, kind: .ring, about: "“the Wi-Fi switch”", text: nil), PilotDrawn(number: 2, kind: .note, about: "“the bold button”", text: "Bold: cmd+B")]
        let listing = PilotMarkLayout.listing(drawn)
        XCTAssertTrue(listing.contains("#1 ring around “the Wi-Fi switch”"), listing)
        XCTAssertTrue(listing.contains("#2 note “Bold: cmd+B”"), listing)
        var known = PilotSituation()
        XCTAssertEqual(known.news(windows: "w", app: "A", menus: "", drawn: listing), "w\n\n" + listing)
        XCTAssertNil(known.news(windows: "w", app: "A", menus: "", drawn: listing))
        XCTAssertEqual(known.news(windows: "w", app: "A", menus: "", drawn: PilotMarkLayout.listing([])), PilotMarkLayout.listing([]))
    }

    @MainActor
    func testDrawingsNeedNoLookAfterwards() {
        XCTAssertTrue(PilotClaudeBrain.tools(pauses: false, helped: true).contains { $0.name == "draw" && $0.description.contains("`what`") })
        XCTAssertFalse(PilotClaudeBrain.tools(pauses: false, helped: false).first { $0.name == "draw" }!.description.contains("found on the screen for you"))
    }

    func testTheAppsOwnEdgesAreOnlyTakenWhenTheyAreAboutTheSameThing() {
        let seen = CGRect(x: 100, y: 100, width: 40, height: 20)
        XCTAssertTrue(PilotJev.fits(CGRect(x: 96, y: 98, width: 48, height: 26), seen))
        XCTAssertFalse(PilotJev.fits(CGRect(x: 0, y: 0, width: 800, height: 600), seen), "the panel around it")
        XCTAssertFalse(PilotJev.fits(CGRect(x: 300, y: 300, width: 40, height: 20), seen))
    }
}

/// Waiting on purpose, and typing only.
final class PilotWaitingTests: XCTestCase {
    func testAWaitForAGivenTimeIsReadAndCapped() throws {
        func read(_ input: String) -> Result<PilotClaudeAction, PilotClaudeAction.Unreadable> { PilotClaudeAction.read(APIToolCall(id: "1", name: "wait_exactly", arguments: input)) }
        XCTAssertEqual(try read(#"{"seconds": 15}"#).get(), .run(.hold(seconds: 15, afterStill: false), modifiers: []))
        XCTAssertEqual(try read(#"{"seconds": "4", "once_still": true}"#).get(), .run(.hold(seconds: 4, afterStill: true), modifiers: []))
        XCTAssertEqual(try read(#"{"seconds": 3600}"#).get(), .run(.hold(seconds: 600, afterStill: false), modifiers: []))
        guard case .failure = read("{}") else { return XCTFail("a wait needs its seconds") }
        XCTAssertEqual(PilotCommand.hold(seconds: 15, afterStill: false).summary, "wait 15 s")
        XCTAssertEqual(PilotCommand.hold(seconds: 4, afterStill: true).summary, "wait until still, then 4 s")
    }

    @MainActor
    func testTheToolsSayHowToWaitAndRead() throws {
        let tools = PilotClaudeBrain.tools(pauses: false, helped: true)
        let wait = try XCTUnwrap(tools.first { $0.name == "wait_exactly" })
        XCTAssertTrue(wait.description.contains("every 15 seconds"))
        XCTAssertTrue(wait.description.contains("the user gave you"))
        // How long to read is worked out, never picked.
        let read = try XCTUnwrap(tools.first { $0.name == "let_them_read" })
        XCTAssertTrue(read.description.contains("you don't choose how long"))
        XCTAssertTrue(read.description.contains("to the end"))
        XCTAssertEqual(try PilotClaudeAction.read(APIToolCall(id: "1", name: "let_them_read", arguments: "{}")).get(), .run(.watch, modifiers: []))
        XCTAssertEqual(PilotCommand.watch.summary, "let them read")
    }

    func testTypingOnlyIsKeptAndNeverOpensTheMicrophone() throws {
        var settings = PilotSettings()
        XCTAssertTrue(settings.listening.opensByItself)
        settings.listening = .typeOnly
        XCTAssertTrue(settings.typeOnly)
        XCTAssertFalse(settings.listening.opensByItself)
        let again = try JSONDecoder().decode(PilotSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.listening, .typeOnly)
        settings.listening = .always
        XCTAssertFalse(settings.typeOnly)
        XCTAssertEqual(settings.listening, .always)
        // Settings saved before there was such a thing still read.
        let old = try JSONDecoder().decode(PilotSettings.self, from: Data(#"{"alwaysListen": false, "holdToTalk": false}"#.utf8))
        XCTAssertEqual(old.listening, .onRequest)
    }
}
