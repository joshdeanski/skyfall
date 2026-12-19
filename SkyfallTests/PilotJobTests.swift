import XCTest
@testable import Skyfall

/// Memory per job, checking results, and what a session costs.
@MainActor
final class PilotJobTests: XCTestCase {
    private typealias Call = StubClaude.Call
    private let memory = PilotJobMemory()

    override func setUp() {
        super.setUp()
        StubClaude.replies = []
        StubClaude.bodies = []
        StubJev.status = 200
        StubJev.answers = [StubJev.answer("more")]
        StubJev.bodies = []
        StubJev.landed = [true]
        StubJev.checks = []
        StubJev.shown = [0.95]
        StubJev.expected = []
    }

    private func session(_ stub: URLProtocol.Type) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [stub]
        return URLSession(configuration: configuration)
    }

    @discardableResult
    private func run(_ task: String, on desk: FakeDesk = FakeDesk(), history: [String] = [], withJev: Bool = true, reflex: Bool = false) async throws -> PilotOutcome {
        let jev = withJev ? PilotJev(client: PilotJevClient(apiKey: "k", session: session(StubJev.self)), desk: desk) : nil
        let brain = PilotClaudeBrain(configuration: .init(provider: PilotClaudeBrainTests.provider, modelID: "claude-sonnet-5-5", apiKey: "k", headers: []),
                                     desk: desk, client: APIClient(session: session(StubClaude.self)), jev: jev, jevGoesFirst: reflex, memory: memory)
        return try await brain.run(task: task, history: history, context: desk)
    }

    private static let done = Call(name: "done", input: "{}", own: true)
    private static func key(_ keys: String) -> Call { Call(name: "key", input: #"{"text":"\#(keys)"}"#) }
    private static func expect(_ what: String, within: Double = 0.5) -> Call { Call(name: "expect", input: #"{"what":"\#(what)","within":\#(within)}"#, own: true) }
    private static let drag = Call(name: "left_click_drag", input: #"{"start_coordinate":[100,100],"coordinate":[200,200]}"#)

    private var sent: [[String: Any]] { StubClaude.bodies.last?["messages"] as? [[String: Any]] ?? [] }
    private var sentText: String { String(describing: sent) }

    // MARK: Memory

    func testTheSameJobKeepsItsWholeConversation() async throws {
        StubClaude.replies = [.calls([Self.key("cmd+9"), Self.done]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        try await run("draw a house", on: desk, reflex: true)
        XCTAssertEqual(memory.about, ["draw a house", "(in the app Paper)"])
        desk.goesOnWithJob = true
        try await run("a bit higher", on: desk, history: ["User: draw a house\nYou did: key → done"], reflex: true)
        XCTAssertTrue(sentText.contains("cmd+9"), "what was tried")
        XCTAssertTrue(sentText.contains("draw a house"))
        XCTAssertTrue(sentText.contains("The user says: a bit higher"))
        XCTAssertFalse(sentText.contains("Since then"), "it was there for all of it")
        XCTAssertEqual(sentText.components(separatedBy: "Installed apps").count, 2, "the long list is only sent once")
        XCTAssertEqual(memory.asked, ["draw a house", "a bit higher"])
    }

    func testANewJobStartsFreshWithANoteOfTheOthers() async throws {
        StubClaude.replies = [.calls([Self.key("cmd+9"), Self.done]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        try await run("draw a house", on: desk, reflex: true)
        desk.goesOnWithJob = false
        try await run("check my mail", on: desk, history: ["User: draw a house\nYou did: key → done"], reflex: true)
        XCTAssertFalse(sentText.contains("cmd+9"))
        XCTAssertTrue(sentText.contains("Earlier in this session"))
        XCTAssertEqual(memory.asked, ["check my mail"])
    }

    /// Seen on 19 December 2026: a page of instructions left the screen for good, its screenshot was
    /// dropped a few steps later, and "start again" began a new job without them.
    func testWhatItRemembersOutlivesTheScreenAndARestartInTheSameApp() async throws {
        let note = "The task: eat 3 apples with the worm within 2 minutes."
        StubClaude.replies = [.calls([Call(name: "remember", input: #"{"text": "\#(note)"}"#, own: true), Self.done]), .calls([Self.done]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        desk.appName = "Browser"
        try await run("read the instructions and start", on: desk, reflex: true)
        XCTAssertEqual(memory.notes, [note])

        desk.goesOnWithJob = false
        try await run("start again", on: desk, history: ["User: read the instructions and start"], reflex: true)
        XCTAssertTrue(sentText.contains("What you kept with `remember` in your last job in this app"))
        XCTAssertTrue(sentText.contains(note))
        XCTAssertEqual(memory.notes, [note])

        desk.appName = "Mail"
        try await run("check my mail", on: desk, history: ["User: start again"], reflex: true)
        XCTAssertFalse(sentText.contains(note), "another app's notes aren't about this")
        XCTAssertEqual(memory.notes, [])
    }

    func testShorteningKeepsWhatItRemembered() {
        var messages = [APIMessage(role: .user, text: "The user says: do the task on screen")]
        for step in 0..<400 {
            messages.append(APIMessage(role: .assistant, text: "", toolCalls: [APIToolCall(id: "\(step)", name: "key", arguments: String(repeating: "x", count: 200))]))
            messages.append(APIMessage(role: .tool, text: "OK", toolCallID: "\(step)"))
        }
        PilotClaudeBrain.shorten(&messages, notes: ["Save at least 30 of 50 before 1:40."])
        XCTAssertTrue(messages[0].text.contains("Save at least 30 of 50 before 1:40."))
    }

    /// The clicks of 19 December 2026 that went round the same places three times.
    func testARoundOfClicksDoneAgainIsCaught() {
        let round = [CGPoint(x: 487, y: 110), CGPoint(x: 221, y: 374), CGPoint(x: 403, y: 254), CGPoint(x: 694, y: 428), CGPoint(x: 382, y: 174)]
        let wandering = [CGPoint(x: 424, y: 200), CGPoint(x: 628, y: 228)]
        let done = round + wandering + Array(round.prefix(3))
        XCTAssertEqual(PilotClaudeBrain.roundAgain(done, next: CGPoint(x: 696, y: 430)), 0)
        XCTAssertNil(PilotClaudeBrain.roundAgain(done, next: CGPoint(x: 900, y: 600)), "somewhere new")
        let next = (0..<8).map { _ in CGPoint(x: 800, y: 500) }
        XCTAssertNil(PilotClaudeBrain.roundAgain(next, next: CGPoint(x: 800, y: 500)), "Next, again and again, is no round")
        let two = (0..<8).map { CGPoint(x: $0 % 2 == 0 ? 100 : 300, y: 100) }
        XCTAssertNil(PilotClaudeBrain.roundAgain(two, next: CGPoint(x: 100, y: 100)), "two places in turn is no round")
    }

    func testTheNotesAreShownAgainAsTheJobGoesOn() async throws {
        let note = "The task: clear 3 rows within 2 minutes."
        let look = Call(name: "key", input: #"{"text":"Left"}"#)
        StubClaude.replies = [.calls([Call(name: "remember", input: #"{"text": "\#(note)"}"#, own: true), look])] + (0..<6).map { _ in .calls([look]) } + [.calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        try await run("read it and play", reflex: true)
        let lastSent = String(describing: (StubClaude.bodies.last?["messages"] as? [[String: Any]])?.suffix(4) ?? [])
        XCTAssertTrue(sentText.contains("What you've kept with `remember`"))
        XCTAssertTrue(sentText.components(separatedBy: note).count >= 3, "kept, and shown again")
        _ = lastSent
    }

    func testThePictureShowsTheWindowWhenTheWholeScreenWouldBeTooSmall() {
        let big = CGRect(x: 0, y: 0, width: 2240, height: 1260)
        let window = CGRect(x: 300, y: 60, width: 1550, height: 900)
        let area = PilotController.focusArea(display: big, front: window)
        XCTAssertEqual(area, window.insetBy(dx: -PilotController.focusMargin, dy: -PilotController.focusMargin))
        XCTAssertNil(PilotController.focusArea(display: big, front: CGRect(x: 0, y: 25, width: 2240, height: 1200)), "it fills the screen")
        XCTAssertNil(PilotController.focusArea(display: CGRect(x: 0, y: 0, width: 1280, height: 800), front: window), "the screen fits as it is")
        XCTAssertNil(PilotController.focusArea(display: big, front: nil))
    }

    func testAPlaceWhereClicksChangeNothingIsLeftAloneEvenInAJobThatGoesOn() async throws {
        let click = Call(name: "left_click", input: #"{"coordinate":[571,106]}"#)
        let look = Call(name: "screenshot", input: "{}")
        StubClaude.replies = [.calls([click, look]), .calls([click, look]), .calls([click]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        desk.screenMoves = false
        try await run("open the customers page", on: desk, reflex: true)
        XCTAssertTrue(sentText.contains(PilotClaudeBrain.deadEnd))
        XCTAssertEqual(desk.did.filter { if case .click = $0 { true } else { false } }.count, 2)
    }

    func testClaudeIsToldWhetherTheRequestWasTyped() async throws {
        StubClaude.replies = [.calls([Self.done]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        desk.typed = true
        try await run("do the tasks on this page", on: desk, reflex: true)
        XCTAssertTrue(sentText.contains(PilotClaudeBrain.typed))
        desk.typed = false
        desk.goesOnWithJob = false
        try await run("next one", on: desk, history: ["User: do the tasks on this page"], reflex: true)
        XCTAssertTrue(sentText.contains(PilotClaudeBrain.spoken))
    }

    /// "go" after the user stopped a job with a goal: Haiku couldn't tell it from words it shouldn't
    /// trust, wanted a yes for a step already allowed, and gave the job back (19 December 2026).
    func testANudgeAfterAStopGoesOnWithWhatWasAskedBefore() async throws {
        StubClaude.replies = [.calls([Self.done]), .calls([Self.done])]
        var answer = StubJev.answer("more")
        answer["to_an_end"] = ["type": "noul", "noul": 0.95]
        answer["reached"] = ["type": "noul", "noul": 0.95]
        StubJev.answers = [answer]
        let desk = FakeDesk()
        let asked = "Answer each question on this page in turn, until the end screen shows.\n\nNever ask me anything."
        try await run(asked, on: desk, reflex: true)
        desk.goesOnWithJob = true
        try await run("go", on: desk, history: ["User: Answer each question on this page"], reflex: true)
        // Its aim only, not all it said: the curly quotes come out escaped here.
        XCTAssertTrue(sentText.contains("Before this they asked for \\U201cAnswer each question on this page in turn, until the end screen shows.\\U201d. That still stands"))
        XCTAssertTrue(sentText.contains(PilotClaudeBrain.thePicture))
        StubClaude.replies = [.calls([Self.done])]
        try await run("now open the mail app and write to the team", on: desk, history: ["User: go"], reflex: true)
        XCTAssertEqual(sentText.components(separatedBy: "That still stands").count, 2, "a request of its own stands alone")
    }

    func testAStepOnlyTheUserMayDoIsHandedOverAndTheJobGoesOn() async throws {
        let hand = Call(name: "hand_over", input: #"{"ask":"Tick the box: I'll go on from there.","shows":"the box is ticked"}"#, own: true)
        StubClaude.replies = [.calls([hand, Self.key("Return"), Self.done])]
        StubJev.shown = [0.95]
        let desk = FakeDesk()
        try await run("pay for it", on: desk, reflex: true)
        XCTAssertTrue(StubJev.expected.contains("the box is ticked"))
        XCTAssertTrue(desk.did.contains { if case .key("Return") = $0 { true } else { false } }, "what comes after it runs once it's done")
    }

    func testRememberIsReadAndOffered() {
        let call = APIToolCall(id: "1", name: "remember", arguments: #"{"text": "Rows must be cleared within 2 minutes."}"#)
        XCTAssertEqual(try? PilotClaudeAction.read(call).get(), .remember("Rows must be cleared within 2 minutes."))
        if case .success = PilotClaudeAction.read(APIToolCall(id: "2", name: "remember", arguments: "{}")) { XCTFail("nothing to keep") }
        XCTAssertTrue(PilotClaudeBrain.tools(pauses: true).contains { $0.name == "remember" })
        XCTAssertTrue(PilotClaudeBrain.system.contains("`remember`"))
        XCTAssertTrue(PilotClaudeBrain.system.contains("unless the user asks you to follow it"))
    }

    func testWhatHappenedWithoutClaudeIsToldWhenTheJobGoesOn() async throws {
        StubClaude.replies = [.calls([Self.done]), .calls([Self.done])]
        StubJev.answers = [StubJev.answer("more")]
        let desk = FakeDesk()
        try await run("draw a house", on: desk, reflex: true)
        desk.goesOnWithJob = true
        try await run("make it red", on: desk, history: ["User: draw a house\nYou did: nothing → done", "User: scroll down\nYou did: scroll → done"], reflex: true)
        XCTAssertTrue(sentText.contains("Since then"))
        XCTAssertTrue(sentText.contains("User: scroll down"))
        XCTAssertFalse(sentText.contains("User: draw a house"))
    }

    func testAnAnswerAlwaysGoesOn() async throws {
        StubClaude.replies = [.calls([Call(name: "done", input: #"{"message":"Which colour?"}"#, own: true)]), .calls([Self.done])]
        let outcome = try await run("draw a house")
        XCTAssertEqual(outcome, .asked("Which colour?"))
        try await run("draw a house\nYou asked: Which colour?" + PilotPrompt.answeredMarker + "red")
        XCTAssertTrue(sentText.contains("The user answers: red"))
        XCTAssertEqual(sentText.components(separatedBy: "draw a house").count, 2, "not told twice")
    }

    func testWithoutJevTheSameAppMeansTheSameJob() async throws {
        StubClaude.replies = [.calls([Self.done]), .calls([Self.done]), .calls([Self.done])]
        let desk = FakeDesk()
        try await run("draw a house", on: desk, withJev: false)
        try await run("a bit higher", on: desk, withJev: false)
        XCTAssertTrue(sentText.contains("draw a house"))
        desk.inFront = "Ledger"
        try await run("add a row", on: desk, withJev: false)
        XCTAssertFalse(sentText.contains("draw a house"))
    }

    func testAJobCutShortStillMakesSenseToClaude() async throws {
        StubClaude.replies = [.calls([Self.key("Right"), Self.key("Right"), Self.done]), .calls([Self.done])]
        let desk = FakeDesk()
        var running: Task<Void, Error>?
        desk.whenActing = { if $0 == 1 { running?.cancel() } }
        running = Task { try await run("play", on: desk) }
        _ = await running?.result
        XCTAssertEqual(desk.did.count, 1)
        try await run("carry on", on: desk, withJev: false)
        let calls = sent.flatMap { $0["content"] as? [[String: Any]] ?? [] }
        let asked = calls.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["id"] as? String }
        let answered = calls.filter { $0["type"] as? String == "tool_result" }.compactMap { $0["tool_use_id"] as? String }
        XCTAssertEqual(asked, answered, "every action has a result, or Anthropic refuses the request")
        XCTAssertTrue(sentText.contains(PilotClaudeBrain.stopped))
    }

    func testLongJobsAreShortenedWithoutLosingWhatWasAsked() {
        var messages = [APIMessage(role: .user, text: "The user says: the first thing")]
        for step in 0..<400 {
            messages.append(APIMessage(role: .assistant, text: "", toolCalls: [APIToolCall(id: "\(step)", name: "key", arguments: String(repeating: "x", count: 200))]))
            messages.append(APIMessage(role: .tool, text: "OK", toolCallID: "\(step)"))
            if step == 5 { messages.append(APIMessage(role: .user, text: "The user just said: use blue")) }
        }
        let before = messages.count
        PilotClaudeBrain.shorten(&messages)
        XCTAssertLessThan(messages.count, before * 2 / 3)
        XCTAssertTrue(messages[0].text.contains("the first thing") && messages[0].text.contains("use blue"))
        XCTAssertEqual(messages[1].role, .assistant)
        let calls = messages.flatMap(\.toolCalls).map(\.id)
        XCTAssertEqual(calls, messages.compactMap(\.toolCallID))
        let once = messages
        PilotClaudeBrain.shorten(&messages)
        XCTAssertEqual(messages, once, "only now and then, or the cache never helps")
    }

    // MARK: Checking results

    func testWhatWasExpectedLetsItFinishWithoutAnotherLook() async throws {
        StubClaude.replies = [.calls([Self.drag, Self.expect("a line from corner to corner"), Self.done])]
        let desk = FakeDesk()
        try await run("draw a line", on: desk)
        XCTAssertEqual(StubClaude.bodies.count, 1)
        XCTAssertEqual(StubJev.expected, ["a line from corner to corner"])
        XCTAssertEqual(desk.used.filter { $0.model == PilotJevClient.model }.map(\.usage.inputTokens), [1000])
    }

    private static func done(shows: String) -> Call { Call(name: "done", input: #"{"shows":"\#(shows)"}"#, own: true) }

    func testJevLooksInsteadOfClaudeAtTheEnd() async throws {
        StubClaude.replies = [.calls([Self.drag, Call(name: "screenshot", input: "{}"), Self.done(shows: "a line from corner to corner")])]
        try await run("draw a line")
        XCTAssertEqual(StubClaude.bodies.count, 1, "no second reply only to look")
        XCTAssertEqual(StubJev.expected, ["a line from corner to corner"])

        // Already checked a moment ago: not again.
        StubJev.expected = []
        StubClaude.replies = [.calls([Self.drag, Self.expect("a square"), Self.done(shows: "a square")])]
        try await run("draw a square")
        XCTAssertEqual(StubJev.expected, ["a square"])
        // Claude saw the screen before it finished: nothing to check.
        StubJev.expected = []
        StubClaude.replies = [.calls([Self.done(shows: "a square")])]
        try await run("is it done")
        XCTAssertEqual(StubJev.expected, [])
    }

    private static func look(_ finished: String) -> Call { Call(name: "look", input: #"{"region":[0,0,100,100],"finished_if":"\#(finished)"}"#, own: true) }

    func testALookThatShowsItsDoneEndsIt() async throws {
        StubClaude.replies = [.calls([Self.drag, Self.look("a line from corner to corner")])]
        let outcome = try await run("draw a line")
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(StubClaude.bodies.count, 1, "no second reply only to say it's done")
        XCTAssertEqual(StubJev.expected, ["a line from corner to corner"])
    }

    func testALookThatDoesntShowItGoesToClaude() async throws {
        StubJev.shown = [0.1]
        StubClaude.replies = [.calls([Self.drag, Self.look("a line")]), .calls([Self.done])]
        try await run("draw a line")
        XCTAssertEqual(StubClaude.bodies.count, 2)
        XCTAssertTrue(sentText.contains("image"))
        // With Jev, looking is Pilot's own tool; without it, Anthropic's.
        XCTAssertTrue(PilotClaudeBrain.computerToolset(helped: true).contains("screenshot"))
        XCTAssertFalse(PilotClaudeBrain.computerToolset().contains("screenshot"))
        for helped in [true, false] { XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(PilotClaudeBrain.computerToolset(helped: helped).utf8))) }
    }

    func testDictationStartsOnceItsReadyAndTakesWhatWasSaidMeanwhile() async throws {
        let dictate = Call(name: "take_dictation", input: #"{"style":"short points","new_lines":true,"shows":"an empty list"}"#, own: true)
        StubClaude.replies = [.calls([Self.key("cmd+n"), dictate])]
        let desk = FakeDesk()
        desk.wordsCanWait = true
        desk.saidAfterFirstAction = "the first thing is the battery"
        let outcome = try await run("write down what i say as points", on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(desk.dictation, .init(style: "short points", newLines: true))
        XCTAssertEqual(StubClaude.bodies.count, 1, "the first words are written down, not sent back to Claude")
        XCTAssertEqual(desk.steering, ["the first thing is the battery"])

        // Not ready yet, so not started.
        StubJev.shown = [0.1]
        StubClaude.replies = [.calls([Self.key("cmd+n"), dictate]), .calls([Self.done])]
        let other = FakeDesk()
        try await run("write down what i say", on: other)
        XCTAssertNil(other.dictation)
        // Only with Jev: nobody else can tell words for the text from requests in time.
        XCTAssertFalse(PilotClaudeBrain.tools(pauses: true).contains { $0.name == "take_dictation" })
    }

    func testClaudeKnowsTheUserIsDictating() async throws {
        StubClaude.replies = [.calls([Self.done])]
        let desk = FakeDesk()
        desk.dictating = "The user is dictating into this."
        try await run("make that bold", on: desk)
        XCTAssertTrue(sentText.contains("The user is dictating into this."))
    }

    func testItIsntFinishedUntilTheScreenShowsIt() async throws {
        StubJev.shown = [0.1]
        StubClaude.replies = [.calls([Self.key("a"), Self.done(shows: "only the small ones are listed")]), .calls([Self.key("b"), Self.done(shows: "only the small ones are listed")]), .calls([Self.key("c"), Self.done(shows: "only the small ones are listed")])]
        let desk = FakeDesk()
        let outcome = try await run("only show the small ones", on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(desk.did.count, 3, "it went on")
        XCTAssertTrue(sentText.contains("you aren't finished yet"))
        XCTAssertEqual(StubClaude.bodies.count, 3, "only doubted twice")
    }

    func testAFailingCheckAtTheEndDoesntHoldItUp() async throws {
        StubJev.status = 500
        StubClaude.replies = [.calls([Self.drag, Self.done(shows: "a line")])]
        try await run("draw a line")
        XCTAssertEqual(StubClaude.bodies.count, 1)
        // Without Jev there's nobody to check it, so Claude isn't asked for it.
        XCTAssertFalse(PilotClaudeBrain.tools(pauses: true).contains { $0.parametersJSON.contains("shows") })
        XCTAssertTrue(PilotClaudeBrain.tools(pauses: true, helped: true).contains { $0.name == "done" && $0.parametersJSON.contains("shows") })
    }

    func testAMissStopsTheChain() async throws {
        StubClaude.replies = [.calls([Self.key("r"), Self.drag, Self.expect("a square"), Self.key("o"), Self.drag, Self.done]), .calls([Self.done])]
        StubJev.shown = [0.1]
        let desk = FakeDesk()
        try await run("draw", on: desk)
        XCTAssertEqual(desk.did.count, 2, "nothing is drawn on top of a miss")
        XCTAssertTrue(sentText.contains("The screen doesn't show that"))
    }

    func testAnUnavailableCheckIsNotAYes() async throws {
        StubClaude.replies = [.calls([Self.drag, Self.expect("a square"), Self.drag]), .calls([Self.done])]
        StubJev.status = 500
        let desk = FakeDesk()
        try await run("draw", on: desk)
        XCTAssertEqual(desk.did.count, 1)
        XCTAssertTrue(sentText.contains("Look for yourself"))
    }

    func testTypingAndDragsThatChangeNothingStopTheChainEvenWithoutJev() async throws {
        for (first, what) in [(Self.drag, "drag"), (Call(name: "type", input: #"{"text":"hello"}"#), "typing")] {
            StubClaude.replies = [.calls([first, Self.drag, Self.drag, Self.done]), .calls([Self.done])]
            let desk = FakeDesk()
            desk.screenMoves = false
            try await run("draw", on: desk, withJev: false)
            XCTAssertEqual(desk.did.count, 1)
            XCTAssertTrue(sentText.contains("nothing on the screen changed after the \(what)"))
        }
    }

    func testALongBlindStretchEndsWithALook() async throws {
        StubClaude.replies = [.calls(Array(repeating: Self.drag, count: 40) + [Self.done]), .calls([Self.done])]
        let desk = FakeDesk()
        try await run("draw", on: desk, withJev: false)
        XCTAssertEqual(desk.did.count, PilotClaudeBrain.mostUnconfirmed)

        // Each check that passes starts the count again.
        StubClaude.replies = [.calls((1...40).flatMap { $0 % 5 == 0 ? [Self.drag, Self.expect("shape \($0)")] : [Self.drag] } + [Self.done])]
        let checked = FakeDesk()
        try await run("draw", on: checked)
        XCTAssertEqual(checked.did.count, 40)
    }

    func testAWrongDoubtCantKeepARequestGoing() async throws {
        let reply = StubClaude.Reply.calls([Self.drag, Self.expect("a square"), Self.done])
        StubClaude.replies = [reply, reply, reply, reply, reply]
        StubJev.shown = [0.1]
        let outcome = try await run("draw")
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(StubClaude.bodies.count, 3)
    }

    func testASwitchThatMayAlreadyBeSetIsLookedAtFirst() async throws {
        StubClaude.replies = [.calls([Self.done])]
        StubJev.answers = [StubJev.answer("click").merging(["already": ["type": "noul", "noul": 0.8]]) { $1 }]
        let desk = FakeDesk()
        try await run("turn it off", on: desk, reflex: true)
        XCTAssertTrue(desk.did.isEmpty)
        XCTAssertEqual(StubClaude.bodies.count, 1)
    }

    func testWhatTheOtherEngineHeardIsPassedOn() async throws {
        StubClaude.replies = [.calls([Self.done])]
        let desk = FakeDesk()
        desk.alsoHeard = "more"
        try await run("Duby Mo", on: desk)
        XCTAssertTrue((((sent[0]["content"] as? [[String: Any]])?[0]["text"] as? String) ?? "").hasSuffix("Duby Mo (or maybe: “more”)"))
    }

    // MARK: Cost

    func testCostPerModel() {
        let usage = TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000, cachedTokens: 1_000_000, cacheWriteTokens: 1_000_000)
        var claude = PilotSpend()
        claude.add(usage, model: "claude-sonnet-5-5")
        XCTAssertEqual(claude.dollars ?? 0, 2 + 2.5 + 0.1 + 1, accuracy: 0.0001)
        var jev = PilotSpend()
        jev.add(TokenUsage(inputTokens: 1_000_000, outputTokens: 999), model: PilotJevClient.model, on: PilotPrice.jevFullPriceFrom.addingTimeInterval(-1))
        XCTAssertEqual(jev.dollars ?? 0, 0.021, accuracy: 0.00001)
        jev.add(TokenUsage(inputTokens: 1_000_000, outputTokens: 999), model: PilotJevClient.model, on: PilotPrice.jevFullPriceFrom)
        XCTAssertEqual(jev.dollars ?? 0, 0.063, accuracy: 0.00001)
        XCTAssertEqual(PilotPrice.of("claude-haiku-5-5", prompt: 100_001, on: Date())?.input, 0.50)
        var other = PilotSpend()
        other.add(usage, model: "something-else")
        XCTAssertNil(other.dollars, "no price is better than a wrong one")
        XCTAssertEqual(other.input, 1_000_000)
    }

    func testTheCostIsAtTheTopOfTheDetailsAndStaysRight() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-cost-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try XCTUnwrap(PilotSessionLog(header: ["Brain: test"], in: folder))
        let recorder = PilotSessionRecorder(log: log)
        recorder.begin("draw", source: "typed", task: "draw", isAnswer: false)
        for _ in 0..<3 {
            recorder.usage(TokenUsage(inputTokens: 10, outputTokens: 400, cachedTokens: 8_000, cacheWriteTokens: 1_500), model: "claude-sonnet-5-5")
            recorder.usage(TokenUsage(inputTokens: 2_000, outputTokens: 60), model: PilotJevClient.model)
            recorder.note("something happened")
        }
        recorder.end("done")
        recorder.finishSession(reason: "test")
        log.close(reason: "test")
        let details = try String(contentsOf: log.detailsFolder.appendingPathComponent("details.txt"), encoding: .utf8)
        print(details)
        let lines = details.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].hasPrefix("TOKENS AND COST"))
        func cells(_ name: String) -> [String] { lines.first { $0.hasPrefix(name) }?.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? [] }
        XCTAssertEqual(cells("Claude"), ["Claude (claude-sonnet-5-5)", "3", "30", "4,500", "24,000", "1,200", "$0.0257"])
        XCTAssertEqual(cells("Jev").prefix(3), ["Jev (jev-1.16.0)", "3", "6,000"])
        XCTAssertEqual(cells("Total").prefix(2), ["Total", "6"])
        XCTAssertTrue(lines[PilotSpendTable.lines].hasPrefix("Skyfall session"), "nothing after it is overwritten")
        XCTAssertEqual(details.components(separatedBy: "something happened").count, 4)
        XCTAssertTrue(try String(contentsOf: log.url, encoding: .utf8).contains("about $0.02"))
    }
}
