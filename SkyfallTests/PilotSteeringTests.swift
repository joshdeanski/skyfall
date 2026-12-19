import XCTest
@testable import Skyfall

/// What the user says while Pilot works, through the app's own code: PilotController, PilotSteering,
/// PilotJev and the Claude engine are the real ones. Only the network and the Mac are pretend.
@MainActor
final class PilotSteeringTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubClaude.replies = []
        StubClaude.bodies = []
        StubJev.status = 200
        StubJev.answers = []
        StubJev.meaning = [:]
        StubJev.sorted = []
        StubJev.landed = [true]
        StubJev.shown = [0.95]
        // The app reads the user's own key, and nothing said in here may go out with it.
        let voice = PilotController.shared.voice, judge = voice.sentence.judge
        voice.sentence.judge = nil
        addTeardownBlock { @MainActor in voice.sentence.judge = judge }
    }

    private static func means(ends: Double = 0.02, other: Double = 0.02, wrong: Double = 0.02, later: Double = 0.02, adds: Double = 0.02, asks: Double = 0.98) -> [String: Double] {
        ["ends": ends, "other_job": other, "wrong_now": wrong, "for_later": later, "adds": adds, "asks": asks]
    }

    private func session(_ stub: URLProtocol.Type) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [stub]
        return URLSession(configuration: configuration)
    }

    /// Eight key presses in one reply, with `say` called during the second.
    private func play(_ say: @escaping (PilotController) async -> Void) async -> (desk: FakeDesk, next: [String], messages: String) {
        StubClaude.replies = [.calls((1...8).map { _ in .init(name: "key", input: #"{"text":"Right"}"#) } + [.init(name: "done", input: "{}", own: true)]),
                              .calls([.init(name: "done", input: "{}", own: true)])]
        let app = PilotController.shared, desk = FakeDesk()
        var next: [String] = []
        desk.app = app
        desk.whenActing = { count in if count == 2 { await say(app) } }
        let jev = PilotJev(client: PilotJevClient(apiKey: "k", session: session(StubJev.self)), desk: desk)
        let brain = PilotClaudeBrain(configuration: .init(provider: PilotClaudeBrainTests.provider, modelID: "claude-sonnet-5-5", apiKey: "k", headers: []),
                                     desk: desk, client: APIClient(session: session(StubClaude.self)), jev: jev)
        app.start("draw a house", with: ProxyBrain(brain: brain, desk: desk), sorter: jev) { next.append($0) }
        let deadline = Date().addingTimeInterval(10)
        while app.isRunning, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(app.isRunning)
        try? await Task.sleep(for: .milliseconds(80))
        return (desk, next, String(describing: StubClaude.bodies.last?["messages"] ?? ""))
    }

    func testAddingSomethingNeverInterrupts() async {
        StubJev.meaning["add a dog as well"] = Self.means(adds: 0.97)
        let result = await play { $0.handleSpeech("add a dog as well", source: "voice") }
        XCTAssertEqual(result.desk.did.count, 8, "the chain runs to its end")
        XCTAssertEqual(StubClaude.bodies.count, 2, "and the new words are worked in instead of finishing")
        XCTAssertTrue(result.messages.contains("the user added: add a dog as well"))
        XCTAssertTrue(result.next.isEmpty)
    }

    func testACorrectionFinishesTheActionInHandAndRethinks() async {
        StubJev.meaning["not there, move it left"] = Self.means(wrong: 0.96)
        let result = await play { app in
            app.handleSpeech("not there, move it left", source: "voice")
            await app.wordsSorted()
        }
        XCTAssertEqual(result.desk.did.count, 2, "the action in hand is finished, the rest isn't done")
        XCTAssertTrue(result.messages.contains("The user just said: not there, move it left"))
        XCTAssertTrue(result.next.isEmpty)
    }

    func testQuittingStopsAndDoesTheOtherThing() async {
        StubJev.meaning["quit this and open something else"] = Self.means(ends: 0.97, other: 0.9)
        let result = await play { app in
            app.handleSpeech("quit this and open something else", source: "voice")
            await app.wordsSorted()
        }
        XCTAssertLessThanOrEqual(result.desk.did.count, 2)
        XCTAssertEqual(result.next, ["quit this and open something else"])
    }

    func testAJobThatWasStoppedCantEndTheNextOne() async {
        // Pays no attention to being stopped, and reports in late.
        final class Slow: PilotBrain {
            let ms: Int
            init(_ ms: Int) { self.ms = ms }
            func run(task: String, history: [String], context: PilotRunContext) async throws -> PilotOutcome {
                let ms = ms
                await Task.detached { try? await Task.sleep(for: .milliseconds(ms)) }.value
                return .done(nil)
            }
        }
        let app = PilotController.shared
        app.start("first", with: Slow(100)) { _ in }
        app.stop()
        app.start("second", with: Slow(400)) { _ in }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(app.isRunning)
        app.stop()
        try? await Task.sleep(for: .milliseconds(300))
    }

    func testWordsDuringTheSafetyPauseCallItOff() async {
        StubJev.meaning["and tell them to bring their laptops"] = Self.means(adds: 0.97)
        var first: Bool?, second: Bool?, took = 0.0
        _ = await play { app in
            async let going = app.confirm("Sending…", seconds: 0.3)
            try? await Task.sleep(for: .milliseconds(200))
            app.steering.hearing("and tell them")
            try? await Task.sleep(for: .milliseconds(300))
            app.handleSpeech("and tell them to bring their laptops", source: "voice")
            first = await going
            let began = Date()
            second = await app.confirm("Sending…", seconds: 0.4)
            took = Date().timeIntervalSince(began)
        }
        XCTAssertEqual(first, false, "it waited for the end of the sentence, and nothing was sent without the addition")
        XCTAssertEqual(second, true)
        XCTAssertGreaterThan(took, 0.38, "the first countdown can't cut the second one short")
    }

    func testAPlainStopNeedsNobodysOpinion() async {
        let result = await play { $0.handleSpeech("Yeah, stop.", source: "voice") }
        XCTAssertLessThanOrEqual(result.desk.did.count, 2)
        XCTAssertTrue(StubJev.sorted.isEmpty)
        XCTAssertTrue(result.next.isEmpty)
    }

    func testDontStopDoesntStop() async {
        StubJev.meaning["Don't stop"] = Self.means(asks: 0.05)
        let result = await play { $0.handleSpeech("Don't stop", source: "voice") }
        XCTAssertEqual(result.desk.did.count, 8)
        XCTAssertEqual(StubClaude.bodies.count, 1, "nothing to add, so nothing to come back for")
    }

    func testWhenJevFailsItRethinksInsteadOfCarryingOn() async {
        let result = await play { app in
            app.handleSpeech("mumble mumble", source: "voice")
            await app.wordsSorted()
        }
        XCTAssertEqual(result.desk.did.count, 2)
        XCTAssertTrue(result.messages.contains("mumble mumble"))
    }

    func testWordsThatSoundLikeStopHoldTheNextActionUntilTheRestIsHeard() async {
        StubJev.meaning["close this tab"] = Self.means(ends: 0.95)
        StubJev.meaning["close this tab after this move"] = Self.means(ends: 0.8, later: 0.97)
        var during = 0
        let result = await play { app in
            app.steering.hearing("close this tab")
            while StubJev.sorted.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            try? await Task.sleep(for: .milliseconds(50))
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                during = StubJev.sorted.count
                app.handleSpeech("close this tab after this move", source: "voice")
            }
        }
        XCTAssertEqual(during, 1)
        XCTAssertEqual(result.desk.did.count, 8, "it turned out to be for later")
        XCTAssertTrue(result.messages.contains("the user added: close this tab after this move"))
    }

    // MARK: On its own

    func testTalkingByItselfHoldsNothing() async {
        let steering = PilotSteering()
        steering.judge = { _ in .carryOn }
        steering.hearing("after this move try and")
        try? await Task.sleep(for: .milliseconds(30))
        let began = Date()
        await steering.clearToAct()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.05)
    }

    func testAVerdictReachedWhileTalkingIsUsedAtOnce() async {
        let steering = PilotSteering()
        var asked = 0
        steering.judge = { _ in asked += 1; return .stop(andDo: true) }
        steering.hearing("quit this and open something")
        try? await Task.sleep(for: .milliseconds(50))
        var told: PilotSense?
        steering.add("Quit this, and open something.") { told = $0 }
        XCTAssertEqual(told, .stop(andDo: true), "without waiting")
        XCTAssertEqual(asked, 1)
    }

    func testAHoldEndsByItselfWhenNothingMoreComes() async {
        let steering = PilotSteering()
        steering.judge = { _ in .stop(andDo: false) }
        steering.hearing("stop doing that")
        try? await Task.sleep(for: .milliseconds(50))
        let began = Date()
        await steering.clearToAct()
        XCTAssertEqual(Date().timeIntervalSince(began), PilotSteering.patience, accuracy: 0.4)
        steering.hearing("stop doing that again")
        steering.hearing("")
        let again = Date()
        await steering.clearToAct()
        XCTAssertLessThan(Date().timeIntervalSince(again), 0.1, "it was only a noise")
    }

    func testEveryCombinationHasAnOutcome() {
        func sense(_ ends: Double, _ other: Double, _ wrong: Double, _ later: Double, _ adds: Double, _ asks: Double) -> PilotSense {
            PilotJev.sense(ends: ends, otherJob: other, wrongNow: wrong, forLater: later, adds: adds, asks: asks)
        }
        XCTAssertEqual(sense(0.9, 0, 0, 0.9, 0, 1), .carryOn, "for later wins over ending it")
        XCTAssertEqual(sense(0.1, 0, 0.9, 0.9, 0, 0.1), .rethink, "don't do that yet")
        XCTAssertEqual(sense(0.9, 0, 0, 0, 0, 0.1), .stop(andDo: false))
        XCTAssertEqual(sense(0.9, 0.9, 0, 0, 0, 1), .stop(andDo: true))
        XCTAssertEqual(sense(0.5, 0.9, 0.1, 0, 0, 1), .stop(andDo: true), "something else, and probably instead of this")
        XCTAssertEqual(sense(0.5, 0, 0, 0, 0, 1), .rethink, "unsure whether it ends")
        XCTAssertEqual(sense(0, 0, 0.5, 0, 0.9, 1), .rethink, "unsure whether something's wrong")
        XCTAssertEqual(sense(0, 0, 0, 0, 0.9, 1), .carryOn)
        XCTAssertEqual(sense(0, 0, 0, 0, 0, 0.1), .nothing)
        XCTAssertEqual(sense(0, 0, 0, 0, 0.5, 0.5), .rethink)
        XCTAssertEqual(PilotJev.sense(ends: 0, otherJob: 0, wrongNow: 0, forLater: 0, adds: 0, asks: 0.1, material: 0.9), .carryOn, "something to write down asks for nothing")
        XCTAssertEqual(PilotJev.sense(ends: 0, otherJob: 0, wrongNow: 0, forLater: 0, adds: 0, asks: 0.1, material: 0.5), .nothing)
    }

    // MARK: Listening

    func testWordsThatOnlyBeginLikeStopAreStillARequest() async {
        let app = PilotController.shared
        var next: [String] = []
        final class Nothing: PilotBrain { func run(task: String, history: [String], context: PilotRunContext) async throws -> PilotOutcome { .done(nil) } }
        app.start("nothing", with: Nothing()) { next.append($0) }
        while app.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        app.handleSpeech("cancel my three o'clock with the dentist tomorrow", source: "voice")
        app.handleSpeech("never mind", source: "voice")
        app.handleSpeech("go to the", source: "voice")
        XCTAssertEqual(next.map { $0.lowercased() }, ["cancel my three o'clock with the dentist tomorrow", "go to the"], "waiting for the rest happens before this")
    }

    func testWhatsSaidWhileDictatingIsWrittenDownOrDone() async {
        let app = PilotController.shared
        var next: [String] = []
        final class Nothing: PilotBrain { func run(task: String, history: [String], context: PilotRunContext) async throws -> PilotOutcome { .done(nil) } }
        app.start("nothing", with: Nothing()) { next.append($0) }
        while app.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        let typed = app.settings.typesWhatISay
        defer { app.settings.typesWhatISay = typed }
        app.settings.typesWhatISay = false
        app.takeDictation(.init())
        XCTAssertFalse(app.isDictating, "with typing what's said off, there's no dictation")
        app.settings.typesWhatISay = true
        app.takeDictation(.init(newLines: true))
        let scribe = app.scribe, judge = app.voice.sentence.judge
        defer { app.endDictation("the end of the test"); app.scribe = scribe; app.voice.sentence.judge = judge }
        var page = PilotWriterTests.Page("")
        let pretend = PilotScribe()
        pretend.field = { page.field }
        pretend.write = { page.type($0); return true }
        app.scribe = pretend
        app.voice.sentence.judge = { said, _ in PilotHeard(finished: 1, use: said.hasPrefix("make") ? .edit : said.hasPrefix("open") ? .request : said.hasPrefix("are you") ? .aside : .words, field: page.field) }
        for said in ["It's quick.", "um", "make that bold", "are you listening", "And light."] { app.handleSpeech(said, source: "voice") }
        await app.deciding?.value
        XCTAssertEqual(page.field.text, "It's quick.\nAnd light.")
        XCTAssertEqual(next, ["make that bold"], "without a model to change the text with, the engine does it")
        XCTAssertNotNil(app.dictating)
        app.handleSpeech("stop", source: "voice")
        XCTAssertFalse(app.isDictating)
        XCTAssertEqual(next, ["make that bold"])
        // Nobody has to say "dictate": the cursor is in text, and they talk.
        app.handleSpeech("It's small.", source: "voice")
        app.handleSpeech("open the calendar", source: "voice")
        await app.deciding?.value
        XCTAssertEqual(page.field.text, "It's quick.\nAnd light. It's small.")
        XCTAssertEqual(next.last, "open the calendar")
        app.takeDictation(.init())
        app.handleSpeech("turn the dictation off", source: "voice")
        XCTAssertFalse(app.isDictating, "without asking anyone what was meant")
    }

    func testNotStoppingIsNotStop() {
        for words in ["Don't stop.", "Keep playing, don't stop", "don’t ever stop", "keep going and do not stop", "Why did you stop?"] {
            XCTAssertEqual(PilotUtterance.classify(words), .instruction(words.trimmingCharacters(in: .punctuationCharacters)), words)
        }
        for words in ["never mind, just stop", "never mind", "stop it", "okay stop", "wait"] { XCTAssertTrue(PilotUtterance.isPlainStop(words), words) }
        for words in ["stop the video", "wait, go back to the start", "don't stop", "stop drawing the cat"] { XCTAssertFalse(PilotUtterance.isPlainStop(words), words) }
        for word in ["on", "that", "this", "in"] { XCTAssertFalse(PilotUtterance.unfinishedEndings.contains(word), word) }
    }

    func testTheOtherHearingIsOnlyPassedOnWhenItDiffers() {
        XCTAssertEqual(PilotVoice.otherHearing(live: "more", exact: "Duby Mo"), "more")
        XCTAssertNil(PilotVoice.otherHearing(live: "open example.com", exact: "Open, uh, example dot com."))
        XCTAssertNil(PilotVoice.otherHearing(live: nil, exact: "hello"))
    }

    // MARK: Real answers

    private struct Case { var task: String; var said: String; var fits: [PilotSense]; var heldBack = false }
    private static let anyStop: [PilotSense] = [.stop(andDo: true), .stop(andDo: false)]
    private static let house = "Draw a house with a garden", game = "Play a board game against the computer and try to win", page = "Fill in the sign-up form on this page"

    /// `heldBack` ones weren't looked at while the questions were being written.
    private static let cases: [Case] = [
        Case(task: house, said: "add a dog", fits: [.carryOn]),
        Case(task: house, said: "It's pretty good, maybe add a little dog as well", fits: [.carryOn]),
        Case(task: game, said: "after this move, try and take its queen", fits: [.carryOn]),
        Case(task: game, said: "close this tab after this move", fits: [.carryOn]),
        Case(task: house, said: "when you're done, save it to the desktop", fits: [.carryOn]),
        Case(task: house, said: "not there, move it left", fits: [.rethink]),
        Case(task: house, said: "a little bit higher", fits: [.rethink]),
        Case(task: house, said: "might need to zoom out a bit", fits: [.rethink]),
        Case(task: house, said: "no, make the roof red instead", fits: [.rethink]),
        Case(task: game, said: "let's quit this, don't worry about saving it", fits: anyStop),
        Case(task: game, said: "quit this and open something else", fits: [.stop(andDo: true)]),
        Case(task: game, said: "let's close this tab and then open the drawing app", fits: [.stop(andDo: true)]),
        Case(task: house, said: "that's enough, you can stop now", fits: anyStop),
        Case(task: game, said: "don't stop", fits: [.nothing, .carryOn]),
        Case(task: game, said: "keep playing, don't stop", fits: [.nothing, .carryOn]),
        Case(task: house, said: "yeah that's looking really good", fits: [.nothing, .carryOn]),
        Case(task: house, said: "put a sun in the top corner too", fits: [.carryOn], heldBack: true),
        Case(task: house, said: "oh and give it a chimney", fits: [.carryOn], heldBack: true),
        Case(task: page, said: "then send me a screenshot of it at the end", fits: [.carryOn], heldBack: true),
        Case(task: game, said: "next turn, move your knight out", fits: [.carryOn], heldBack: true),
        Case(task: page, said: "that's the wrong email, use my work one", fits: [.rethink], heldBack: true),
        Case(task: house, said: "the door is way too big", fits: [.rethink], heldBack: true),
        Case(task: game, said: "no don't move that one", fits: [.rethink], heldBack: true),
        Case(task: page, said: "forget about this form, I'll do it myself later", fits: anyStop, heldBack: true),
        Case(task: house, said: "scrap that and play some music", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: game, said: "I'm bored of this, let's do something else", fits: anyStop, heldBack: true),
        Case(task: page, said: "okay leave it there", fits: anyStop, heldBack: true),
        Case(task: game, said: "haha nice one", fits: [.nothing, .carryOn], heldBack: true),
        Case(task: house, said: "no mum I'm on the computer", fits: [.nothing, .carryOn], heldBack: true),
        Case(task: game, said: "you can't stop now you're winning", fits: [.nothing, .carryOn], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "and tell them to bring their laptops", fits: [.carryOn], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "also cc the finance people", fits: [.carryOn], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "once it's sent, open my calendar", fits: [.carryOn], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "actually it's on Thursday not Friday", fits: [.rethink], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "that sounds too formal", fits: [.rethink], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "don't send it yet", fits: [.carryOn, .rethink], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "actually don't bother, I'll call them instead", fits: anyStop, heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "leave the email and check the weather for me", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: "Write an email to the team about the meeting on Friday", said: "yep perfect", fits: [.carryOn, .nothing], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "oh and look at hotels near the beach too", fits: [.carryOn], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "only the morning ones", fits: [.carryOn, .rethink], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "not that airline, I hate them", fits: [.rethink], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "wrong month", fits: [.rethink], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "cancel that, we're not going anymore", fits: anyStop, heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "close the browser and get back to my spreadsheet", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "after that find me a rental car", fits: [.carryOn], heldBack: true),
        Case(task: "Find a cheap flight to Melbourne next weekend", said: "wow that's expensive", fits: [.carryOn, .nothing], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "add some jazz in there as well", fits: [.carryOn], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "no, nothing with vocals", fits: [.rethink], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "that one's already in there", fits: [.carryOn, .rethink, .nothing], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "stop the music when the list is finished", fits: [.carryOn], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "that'll do, thanks", fits: [.nothing, .stop(andDo: false), .stop(andDo: true)], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "never mind the playlist, just play the radio", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: "Make a playlist of relaxing songs", said: "hang on, the doorbell", fits: [.carryOn, .rethink, .nothing, .stop(andDo: false), .stop(andDo: true)], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "you're typing in the wrong column", fits: [.rethink], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "go back, you skipped one", fits: [.rethink], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "make the totals bold too", fits: [.carryOn], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "keep going, you're doing great", fits: [.carryOn, .nothing], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "that's all I needed, leave the rest", fits: anyStop, heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "shut this down and start the film", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: "Add last month's expenses to the spreadsheet", said: "close the file when you're done with it", fits: [.carryOn], heldBack: true),
        Case(task: "Solve today's crossword", said: "seven down is wrong", fits: [.rethink], heldBack: true),
        Case(task: "Solve today's crossword", said: "don't quit until it's all filled in", fits: [.carryOn, .nothing], heldBack: true),
        Case(task: "Solve today's crossword", said: "I give up on this one, open the news", fits: [.stop(andDo: true)], heldBack: true),
        Case(task: "Solve today's crossword", said: "did you see the game last night", fits: [.carryOn, .nothing], heldBack: true),
        Case(task: "Solve today's crossword", said: "let's not do this anymore", fits: anyStop, heldBack: true),
        Case(task: "Crop and brighten this photo", said: "a bit less bright", fits: [.rethink], heldBack: true),
        Case(task: "Crop and brighten this photo", said: "and then rotate it", fits: [.carryOn], heldBack: true),
        Case(task: "Crop and brighten this photo", said: "undo that last one", fits: [.rethink], heldBack: true),
        Case(task: "Crop and brighten this photo", said: "quit the app and don't save", fits: anyStop, heldBack: true)
    ]

    /// The real Jev on the cases above, through the app's own questions and rules. Off unless it's
    /// given a key: `TEST_RUNNER_JEV_KEY_FILE=… xcodebuild test …`. Only these words are sent.
    func testRealJevSortsNewWords() async throws {
        guard let path = ProcessInfo.processInfo.environment["JEV_KEY_FILE"], let key = try? String(contentsOfFile: path, encoding: .utf8) else { throw XCTSkip("needs a key") }
        let jev = PilotJev(client: PilotJevClient(apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines)), desk: FakeDesk())
        var lines: [String] = [], wrongStops = 0, missedStops = 0, others = 0, times: [Int] = []
        func stops(_ sense: PilotSense) -> Bool { if case .stop = sense { return true }; return false }
        for item in Self.cases {
            let began = ContinuousClock.now
            let sense = try await jev.sense(of: item.said, task: item.task, justDid: [])
            times.append((ContinuousClock.now - began).milliseconds)
            let right = item.fits.contains(sense)
            if !right {
                if stops(sense) { wrongStops += item.fits.contains(where: stops) ? 0 : 1 }
                if !stops(sense), item.fits.contains(where: stops) { missedStops += 1 } else if !stops(sense) || item.fits.contains(where: stops) { others += 1 }
            }
            lines.append("\(right ? "right" : "WRONG")\(item.heldBack ? " (held back)" : "") “\(item.said)” → \(sense.title)")
        }
        times.sort()
        lines.append("wrong stops \(wrongStops), missed stops \(missedStops), other mistakes \(others), of \(Self.cases.count); median \(times[times.count / 2]) ms, slowest \(times.last!) ms")
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.lifetime = .keepAlways
        add(attachment)
        print(lines.joined(separator: "\n"))
        XCTAssertEqual(wrongStops, 0)
        XCTAssertEqual(missedStops, 0)
        XCTAssertLessThanOrEqual(others, 3)
    }
}

/// Runs the Claude engine against the pretend Mac while the controller runs the job.
@MainActor
private final class ProxyBrain: PilotBrain {
    let brain: PilotClaudeBrain, desk: FakeDesk
    init(brain: PilotClaudeBrain, desk: FakeDesk) { self.brain = brain; self.desk = desk }
    func run(task: String, history: [String], context: PilotRunContext) async throws -> PilotOutcome {
        try await brain.run(task: task, history: history, context: desk)
    }
}
