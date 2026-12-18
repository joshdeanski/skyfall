import XCTest
@testable import Skyfall

/// Writing down what's said, and knowing when a sentence is over.
@MainActor
final class PilotDictationTests: XCTestCase {
    private var page = PilotWriterTests.Page("")
    private var asked: [String] = [], notes: [String] = []

    /// A scribe working in a made-up field, with a model that answers with `steps`.
    private func scribe(_ text: String, steps: String = "", tidied: String? = nil) -> PilotScribe {
        page = PilotWriterTests.Page(text)
        asked = []
        let scribe = PilotScribe()
        scribe.field = { self.page.field }
        scribe.select = { self.page.field.selection = $0; return true }
        scribe.write = { self.page.type($0); return true }
        scribe.press = { self.page.take(.press($0)) }
        scribe.menu = { self.page.take(.menu($0)) }
        scribe.ask = { question in
            self.asked.append(question)
            // In pieces, as it arrives.
            return AsyncThrowingStream { stream in
                for piece in steps.split(separator: "", omittingEmptySubsequences: false) { stream.yield(String(piece)) }
                stream.finish()
            }
        }
        if let tidied { scribe.tidy = { _, _, _ in tidied } }
        scribe.note = { self.notes.append($0) }
        return scribe
    }

    func testWhatIsSaidIsTypedWhereItBelongs() async {
        let list = "Shopping\n\t•\tMilk"
        var scribe = scribe(list)
        var result = await scribe.type("Bread.", setup: .init(newLines: true))
        XCTAssertEqual(result, .done)
        XCTAssertEqual(page.field.text, list + "\n\t•\tBread.")
        result = await scribe.newLine()
        _ = await scribe.type("Two lemons.", setup: .init(newLines: true))
        XCTAssertEqual(page.field.text, list + "\n\t•\tBread.\n\t•\tTwo lemons.", "the empty point is used, not skipped")
        scribe = self.scribe("It's red.")
        _ = await scribe.type("Um, and the, the door is blue.")
        XCTAssertEqual(page.field.text, "It's red. And the door is blue.")
    }

    /// "Adding a new line after each audio cut-out, even though it should be one sentence."
    func testTheRestOfASentenceIsJoinedToIt() async {
        let scribe = scribe("Shopping\n\t•\tMaybe we need a way to check the fridge, like.")
        _ = await scribe.type("Say I'm at the shop.", setup: .init(newLines: true), goesOn: true)
        XCTAssertEqual(page.field.text, "Shopping\n\t•\tMaybe we need a way to check the fridge, like say I'm at the shop.")
        _ = await scribe.type("Two lemons.", setup: .init(newLines: true), goesOn: false)
        XCTAssertTrue(page.field.text.hasSuffix("\n\t•\tTwo lemons."))
    }

    func testANewLineNeverBreaksAWordOrEndsAList() async {
        let scribe = scribe("Shopping\n\t•\tMilk and bread")
        page.field.selection.location -= 5
        var result = await scribe.newLine()
        XCTAssertEqual(result, .done)
        XCTAssertEqual(page.field.text, "Shopping\n\t•\tMilk and bread\n\t•\t")
        result = await scribe.newLine()
        XCTAssertEqual(page.field.text, "Shopping\n\t•\tMilk and bread\n\t•\t", "one is waiting already")
    }

    /// What went wrong on 17 December: one thing said became three points.
    func testOneThingSaidIsOneEntry() async {
        let scribe = scribe("", tidied: "- Maybe we need a way to type, I mean dictate\n- It could decide\n- And paste it")
        _ = await scribe.type("Maybe we need a way to type, I mean dictate, it could decide and paste it", setup: .init(newLines: true))
        XCTAssertFalse(page.field.text.contains("\n"))
    }

    func testTidyingIsOnlyTrustedWhenItsStillWhatWasSaid() async {
        let scribe = scribe("", tidied: "Sure! Here are some tips for a longer battery life that you may want to try today, in no particular order.")
        _ = await scribe.type("It's on Tuesday, no wait, on Wednesday.")
        XCTAssertEqual(page.field.text, "It's on Tuesday, no wait, on Wednesday.")
        scribe.tidy = { _, _, _ in throw URLError(.timedOut) }
        _ = await scribe.type("Or on Friday, I mean Saturday.")
        XCTAssertTrue(page.field.text.hasSuffix("Or on Friday, I mean Saturday."), "a failure never loses a sentence")
        scribe.tidy = { _, _, _ in "It's on Sunday." }
        _ = await scribe.type("It's on Monday, no wait, it's on Sunday.")
        XCTAssertTrue(page.field.text.hasSuffix(" It's on Sunday."))
    }

    func testTheTextIsChangedStepByStep() async {
        var scribe = scribe("Plans\nWe drive on Tuesday.", steps: "{\"select\": \"Tuesday\"}\n{\"type\": \"Thursday\"}")
        var result = await scribe.change("change Tuesday to Thursday", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .done)
        XCTAssertEqual(page.field.text, "Plans\nWe drive on Thursday.")
        scribe = self.scribe("Plans", steps: "{\"other\": true}")
        result = await scribe.change("open the calendar", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .notHere)
        scribe = self.scribe("Plans", steps: "{\"select\": \"Nowhere\"}\n{\"press\": \"backspace\"}")
        result = await scribe.change("delete that", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .notHere, "nothing was changed, so the engine can take over")
        XCTAssertEqual(page.field.text, "Plans")
        scribe = self.scribe("Plans", steps: "I'd be happy to help with that.")
        result = await scribe.change("do it", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .notHere)
        scribe = self.scribe("One", steps: "{\"press\": \"return\"}")
        _ = await scribe.change("new line", orMaybe: nil, earlier: [])
        XCTAssertEqual(page.field.text, "One\n", "Return is pressed in the way that starts a line there")
    }

    /// Seen on 17 December: the text was already right, one more step didn't fit, and the engine then
    /// did the whole thing again on top of it.
    func testAStepThatDoesntFitIsPutRightInASecondGo() async {
        let scribe = scribe("Plans\nWe drive on Tuesday.")
        var replies = ["{\"select\": \"Tuesday\"}\n{\"type\": \"Thursday\"}\n{\"select\": \"Tuesday\"}\n{\"type\": \"!\"}", "{\"finished\": true}"]
        scribe.ask = { question in
            self.asked.append(question)
            let reply = replies.removeFirst()
            return AsyncThrowingStream { $0.yield(reply); $0.finish() }
        }
        let result = await scribe.change("change Tuesday to Thursday", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .done)
        XCTAssertEqual(page.field.text, "Plans\nWe drive on Thursday.", "nothing after the step that didn't fit was done")
        XCTAssertEqual(asked.count, 2)
        XCTAssertTrue(asked[1].contains("We drive on Thursday"), "it sees the text as it is by then")
        XCTAssertTrue(asked[1].contains("didn't fit"))
    }

    /// The model is asked while the pause still lasts, and only once.
    func testAnAnswerAskedForAheadIsUsedOnceAndOnlyIfItStillFits() async {
        var scribe = scribe("Plans\nWe drive on Tuesday.", steps: "{\"select\": \"Tuesday\"}\n{\"type\": \"Thursday\"}")
        scribe.prepare("Change Tuesday to Thursday.", orMaybe: nil, field: page.field, earlier: [])
        var result = await scribe.change("change Tuesday to Thursday", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .done)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(page.field.text, "Plans\nWe drive on Thursday.")
        scribe = self.scribe("Plans", steps: "{\"type\": \"!\"}")
        scribe.prepare("add an exclamation mark", orMaybe: nil, field: page.field, earlier: [])
        page.type(" for May")
        result = await scribe.change("add an exclamation mark", orMaybe: nil, earlier: [])
        XCTAssertEqual(asked.count, 2, "the text had changed, so it was asked again")
        XCTAssertEqual(page.field.text, "Plans for May!")
    }

    func testTextThatCantBeReadIsLeftToTheEngine() async {
        let scribe = scribe("")
        page.field.isReadable = false
        let result = await scribe.change("make that bold", orMaybe: nil, earlier: [])
        XCTAssertEqual(result, .notHere)
        XCTAssertTrue(asked.isEmpty)
        let typed = await scribe.type("Hey Sam.")
        XCTAssertEqual(typed, .done, "but it can be typed into")
    }

    func testNothingIsTypedIntoAPassword() async {
        let scribe = scribe("")
        scribe.blocked = { "a password field has the keyboard" }
        var result = await scribe.type("hello")
        XCTAssertEqual(result, .failed("a password field has the keyboard"))
        scribe.blocked = { nil }
        scribe.field = { nil }
        result = await scribe.type("hello")
        XCTAssertEqual(result, .notHere)
        XCTAssertEqual(page.field.text, "")
    }

    func testTheTidierIsTheSmallestClaudeWithoutThinking() {
        let request = PilotScribe.tidyRequest("and it's loud", soFar: "The fan is big.", setup: .init(style: "short points", newLines: true), provider: PilotClaudeBrainTests.provider, apiKey: "k", headers: [])
        XCTAssertEqual(request.modelID, "claude-haiku-5-5")
        XCTAssertEqual(request.anthropicThinking, .off)
        XCTAssertTrue(request.systemPrompt.contains("short points"))
        XCTAssertTrue(request.messages[0].text.contains("The fan is big."))
        XCTAssertNotNil(PilotPrice.of(PilotScribe.tidyModel, prompt: 100, on: Date()))
    }

    // MARK: What it's for

    /// With answers the real Jev gave (17 Dec 2026, jev-1.16.0).
    func testWhatWordsAreForWhenTheCursorIsInText() {
        func use(_ order: Double, _ does: Double, _ line: Double, _ corrects: Double, _ aside: Double, _ words: Int) -> PilotHeard.Use {
            PilotJev.use(order: order, does: does, line: line, corrects: corrects, aside: aside, words: words)
        }
        XCTAssertEqual(use(0.43, 0.02, 0.02, 0.91, 0.89, 6), .edit, "“No, I said Tuesday, not Thursday”")
        XCTAssertEqual(use(0.41, 0.43, 0.04, 0.02, 0.37, 2), .request, "“Send it”")
        XCTAssertEqual(use(0.44, 0.31, 0.02, 0.02, 0.08, 4), .request, "“Write it to Andrew”")
        XCTAssertEqual(use(0.89, 0.13, 0.04, 0.01, 0.19, 3), .edit)
        XCTAssertEqual(use(0.15, 0.02, 0.13, 0.19, 0.96, 9), .words, "“I kept saying new line and it typed the words”")
        XCTAssertEqual(use(0.06, 0.01, 0.01, 0.02, 0.8, 3), .aside, "“Are you listening?”")
        XCTAssertEqual(use(0.37, 0.89, 0.01, 0.01, 0.6, 3), .request)
        XCTAssertEqual(use(0.95, 0.02, 0.9, 0.02, 0.1, 4), .newLine)
        XCTAssertEqual(use(0.01, 0.03, 0.01, 0.02, 0.05, 8), .words)
        XCTAssertEqual(PilotJev.use(order: 0.31, does: 0.01, line: 0.04, corrects: 0.02, aside: 0.15, setup: 0.99, words: 13), .request, "“I'm going to list a few things, write them down as dot points”")
    }

    func testReturnNeverSendsByAccident() {
        var field = PilotField()
        XCTAssertFalse(PilotController.returnSends(in: field, app: "com.example.writer"))
        field.isInPage = true
        XCTAssertTrue(PilotController.returnSends(in: field, app: "com.example.browser"))
        XCTAssertTrue(PilotController.returnSends(in: PilotField(), app: "com.apple.MobileSMS"))
        XCTAssertTrue(PilotController.returnSends(in: nil, app: "com.google.Chrome"), "a browser that doesn't tell which field it is")
        XCTAssertFalse(PilotController.returnSends(in: nil, app: "com.example.writer"))
        for label in ["Send", "send now", "Post", "Place order", "Pay $20", "Submit"] { XCTAssertTrue(PilotSafety.sends(label), label) }
        for label in ["Sender", "Send later…", "Postcards", "Save", "Resend settings", "Paste", "Compose"] { XCTAssertFalse(PilotSafety.sends(label), label) }
    }

    // MARK: Is the sentence over?

    /// The second engine is often only done at the very end. What was judged without it isn't the answer then.
    func testItAsksAgainOnceTheOtherEngineHeardSomethingElse() async throws {
        let sentence = PilotSentence()
        var asked: [String?] = []
        sentence.judge = { _, other in
            asked.append(other)
            var heard = PilotHeard(finished: 0.9)
            heard.otherIsRight = other != nil
            return heard
        }
        let first = try await sentence.heard("Send age.")
        XCTAssertEqual(first?.otherIsRight, false)
        let second = try await sentence.heard("Send age.", orMaybe: "Send it")
        XCTAssertEqual(second?.otherIsRight, true)
        _ = try await sentence.heard("Send age.", orMaybe: "Send it")
        _ = try await sentence.heard("Send age.")
        XCTAssertEqual(asked, [nil, "Send it"], "known by now, with or without it")
    }

    func testHowLongItWaitsDependsOnWhatTheWordsMean() async {
        let sentence = PilotSentence()
        var asked: [String] = []
        sentence.judge = { said, _ in
            asked.append(said)
            return PilotHeard(finished: said.hasSuffix("the") ? 0.02 : said.hasSuffix("bit") ? 0.5 : 0.96)
        }
        var wait = await sentence.patience(for: "Open the calendar")
        XCTAssertEqual(wait, 0)
        wait = await sentence.patience(for: "The problem is the")
        XCTAssertEqual(wait, PilotSentence.forTheRest)
        wait = await sentence.patience(for: "Move it a bit")
        XCTAssertEqual(wait, PilotSentence.whenUnsure)
        asked = []
        wait = await sentence.patience(for: "okay stop")
        XCTAssertEqual(wait, 0)
        XCTAssertEqual(asked, [], "stop doesn't wait for anyone")
    }

    func testAnAnswerReachedWhileTalkingIsUsedAtOnce() async {
        let sentence = PilotSentence()
        var asked: [String] = []
        sentence.judge = { said, _ in
            asked.append(said)
            try await Task.sleep(for: .milliseconds(100))
            return PilotHeard(finished: 0.96)
        }
        sentence.hearing("put the two windows")
        sentence.hearing("put the two windows side by side")
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(asked, ["put the two windows side by side"], "only once the words stand still")
        let began = Date()
        let wait = await sentence.patience(for: "Put these two windows side by side.")
        XCTAssertEqual(wait, 0)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.05)
        XCTAssertEqual(asked.count, 1, "the engines don't agree on every word, but it ends the same way")
    }

    func testWithoutAnAnswerItGoesByTheLastWord() async {
        let sentence = PilotSentence()
        var wait = await sentence.patience(for: "I want to go to the")
        XCTAssertEqual(wait, PilotSentence.forTheRest)
        wait = await sentence.patience(for: "Turn it on")
        XCTAssertEqual(wait, 0)
        sentence.judge = { _, _ in throw URLError(.notConnectedToInternet) }
        wait = await sentence.patience(for: "Turn it off and")
        XCTAssertEqual(wait, PilotSentence.forTheRest)
        sentence.judge = { _, _ in try await Task.sleep(for: .seconds(20)); return PilotHeard(finished: 0) }
        let began = Date()
        wait = await sentence.patience(for: "Turn it up")
        XCTAssertEqual(wait, 0)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "a slow answer isn't waited for")
    }

    /// Seen 24 times in the first 57 sentences: the live words, older than the final ones, pushed
    /// the question about those aside, and a half sentence went through.
    func testLateLiveWordsDontCancelTheLastQuestion() async {
        let sentence = PilotSentence()
        var asked: [String] = []
        sentence.judge = { said, _ in
            asked.append(said)
            try await Task.sleep(for: .milliseconds(260))
            return PilotHeard(finished: 0.02)
        }
        sentence.began()
        sentence.hearing("the pulse app is not a free")
        let waiting = Task { await sentence.patience(for: "So the Pulse app isn't a free") }
        try? await Task.sleep(for: .milliseconds(20))
        sentence.hearing("the pulse app is not a")
        let wait = await waiting.value
        XCTAssertEqual(wait, PilotSentence.forTheRest)
        XCTAssertEqual(asked.last, "So the Pulse app isn't a free")
        sentence.began()
        sentence.hearing("open source app")
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(asked.last, "open source app", "and it listens again once they go on")
    }

    /// Some browsers don't say where the keyboard is. Then the picture has to show a box being written in.
    func testAnAppThatDoesntTellIsLookedAt() async throws {
        func noul(_ value: Double) -> [String: Any] { ["type": "noul", "noul": value] }
        for (box, use) in [(0.95, PilotHeard.Use.words), (0.3, .request)] {
            StubJev.status = 200
            StubJev.bodies = []
            StubJev.answers = [["finished": noul(0.9), "order": noul(0), "does": noul(0), "line": noul(0), "corrects": noul(0), "aside": noul(0), "setup": noul(0), "sends": noul(0), "box": noul(box)]]
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubJev.self]
            let desk = FakeDesk(), jev = PilotJev(client: PilotJevClient(apiKey: "k", session: URLSession(configuration: configuration)), desk: desk)
            let heard = try await jev.heard("Hey Sam, I'm late.", .init(field: PilotField(app: "Browser", isInPage: true, isReadable: false), window: desk.window))
            XCTAssertEqual(heard.use, use)
            XCTAssertEqual(heard.field == nil, use == .request)
            XCTAssertNotNil(StubJev.bodies[0]["assets"], "the picture goes along in the same question")
        }
        // In the middle of a job, "yeah, the first one" is an answer, not text for the box that's open.
        StubJev.answers = [["finished": noul(0.9), "order": noul(0.2), "does": noul(0.1), "line": noul(0), "corrects": noul(0), "aside": noul(0.4), "setup": noul(0), "sends": noul(0), "box": noul(0.98), "same_job": noul(0.8)]]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubJev.self]
        let desk = FakeDesk(), jev = PilotJev(client: PilotJevClient(apiKey: "k", session: URLSession(configuration: configuration)), desk: desk)
        let heard = try await jev.heard("Yeah, the first one.", .init(field: PilotField(app: "Browser", isInPage: true, isReadable: false), job: ["draft an email"], window: desk.window))
        XCTAssertEqual(heard.use, .request)
    }

    /// "Another one", "number two" and "remove" were all typed as they were said (18 December 2026). A few
    /// words that may be about the text go to the model that sees it; what's plainly text is typed at once.
    func testAFewWordsThatMayBeAboutTheTextAreLeftToTheModel() async throws {
        func noul(_ value: Double) -> [String: Any] { ["type": "noul", "noul": value] }
        func heard(_ said: String, _ order: Double, _ line: Double, _ corrects: Double, about: Double = 0.2, hands: Double = 0.4, in field: PilotField) async throws -> PilotHeard {
            StubJev.status = 200
            StubJev.bodies = []
            StubJev.answers = [["finished": noul(0.9), "order": noul(order), "does": noul(0.02), "line": noul(line), "corrects": noul(corrects), "aside": noul(0.05),
                                "setup": noul(0.01), "about": noul(about), "hands": noul(hands), "sends": noul(0), "goes_on": noul(0.05)]]
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubJev.self]
            let jev = PilotJev(client: PilotJevClient(apiKey: "k", session: URLSession(configuration: configuration)), desk: FakeDesk())
            return try await jev.heard(said, .init(field: field))
        }
        let page = PilotWriterTests.Page("1. Tell me why it was slow.").field
        let numberTwo = try await heard("Number two.", 0.12, 0.47, 0.05, in: page)
        XCTAssertEqual(numberTwo.use, .edit)
        let thanks = try await heard("Thanks so much.", 0.01, 0, 0.02, in: page)
        XCTAssertEqual(thanks.use, .words)
        let sentence = try await heard("Tell me why it stopped playing and I had to prompt it again.", 0.12, 0.47, 0.05, in: page)
        XCTAssertEqual(sentence.use, .words, "a whole sentence is text")
        var unreadable = page
        unreadable.isReadable = false
        let unknown = try await heard("Number two.", 0.12, 0.47, 0.05, in: unreadable)
        XCTAssertEqual(unknown.use, .words, "without the text, the model can't decide better")
        // With words selected, Jev is told which.
        var selected = PilotWriterTests.Page("2. Tell me why. Number three.").field
        selected.selection = NSRange(location: 16, length: 13)
        _ = try await heard("Remove?", 0.84, 0.02, 0.51, in: selected)
        XCTAssertEqual((StubJev.bodies[0]["state"] as? [String: Any])?["selected_text"] as? String, "Number three.")
        // "Type in please have a look …": typed, without the words that were for Pilot.
        let told = try await heard("Type in please have a look at my current log and tell me why.", 0.4, 0.01, 0.02, about: 0.55, hands: 0.71, in: PilotField())
        XCTAssertEqual(told.use, .words)
        XCTAssertTrue(told.toldHow)
        XCTAssertFalse(sentence.toldHow)
    }

    /// Pilot's own message on screen: only then is Jev asked whether they want it gone.
    func testJevIsAskedAboutPilotsMessageOnlyWhileItsUp() async throws {
        func noul(_ value: Double) -> [String: Any] { ["type": "noul", "noul": value] }
        StubJev.status = 200
        StubJev.bodies = []
        StubJev.answers = [["finished": noul(0.95), "sends": noul(0), "closes_message": noul(0.99)]]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubJev.self]
        let jev = PilotJev(client: PilotJevClient(apiKey: "k", session: URLSession(configuration: configuration)), desk: FakeDesk())
        var moment = PilotJev.Moment()
        moment.message = "Should I keep playing from here?"
        let heard = try await jev.heard("Dismiss your latest message.", moment)
        XCTAssertTrue(heard.closesMessage)
        XCTAssertEqual((StubJev.bodies[0]["state"] as? [String: Any])?["assistant_message"] as? String, "Should I keep playing from here?")
        let without = try await jev.heard("Dismiss your latest message.", .init())
        XCTAssertNil((StubJev.bodies[1]["questions"] as? [String: Any])?["closes_message"])
        XCTAssertFalse(without.closesMessage, "nothing on screen, nothing to close")
    }

    func testJevIsToldWhatMatters() async throws {
        StubJev.status = 200
        StubJev.bodies = []
        func noul(_ value: Double) -> [String: Any] { ["type": "noul", "noul": value] }
        StubJev.answers = [["finished": noul(0.9), "order": noul(0.9), "does": noul(0.1), "line": noul(0), "corrects": noul(0), "aside": noul(0), "sends": noul(0.8), "same_job": noul(0.2),
                            "which": ["type": "choice", "choice": "second", "confidence": 0.9]]]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubJev.self]
        let jev = PilotJev(client: PilotJevClient(apiKey: "k", session: URLSession(configuration: configuration)), desk: FakeDesk())
        let field = PilotWriterTests.Page("A list.").field
        let heard = try await jev.heard("make it red", .init(field: field, orMaybe: "make it bread", justDid: ["typed “x”"], job: ["a list"]))
        XCTAssertEqual(heard.use, .edit)
        XCTAssertTrue(heard.sends)
        XCTAssertTrue(heard.otherIsRight)
        XCTAssertEqual(heard.goesOn, false)
        let state = StubJev.bodies[0]["state"] as? [String: Any]
        XCTAssertEqual(state?["text_before_cursor"] as? String, "A list.")
        // Without a field it's a request, and an answer to a question is never typed.
        let answer = try await jev.heard("red", .init(question: "Which colour?", field: field))
        XCTAssertEqual(answer.use, .request)
        XCTAssertEqual((StubJev.bodies[1]["questions"] as? [String: Any])?.keys.sorted(), ["finished", "sends"])
    }
}
