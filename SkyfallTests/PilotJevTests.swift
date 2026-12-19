import XCTest
@testable import Skyfall

/// Plays back Jev's answers and keeps every request.
final class StubJev: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [[String: [String: Any]]] = []
    /// Whether each click that gets checked registered. The last one repeats.
    nonisolated(unsafe) static var landed: [Bool] = [true]
    nonisolated(unsafe) static var checks: [[String: Any]] = []
    /// What words mean, by the words. Words that aren't here get no answer, as if Jev failed.
    nonisolated(unsafe) static var meaning: [String: [String: Double]] = [:]
    nonisolated(unsafe) static var sorted: [String] = []
    /// Whether the screen shows what's expected. The last one repeats.
    nonisolated(unsafe) static var shown: [Double] = [0.95]
    nonisolated(unsafe) static var expected: [String] = []
    nonisolated(unsafe) static var status = 200
    /// What Jev says to "are their next words to be typed?".
    nonisolated(unsafe) static var writesNext = 0.0
    nonisolated(unsafe) static var bodies: [[String: Any]] = []
    nonisolated(unsafe) static var headers: [String: String] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        }
        let sent = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let questions = sent["questions"] as? [String: Any] ?? [:]
        let answer: [String: [String: Any]]
        if questions["ends"] != nil {
            let said = (sent["state"] as? [String: Any])?["user_said"] as? String ?? ""
            Self.sorted.append(said)
            answer = (Self.meaning[said] ?? [:]).mapValues { ["type": "noul", "noul": $0] }
        } else if questions["shown"] != nil {
            Self.expected.append(((sent["state"] as? [String: Any])?["expected"] as? String) ?? "")
            answer = ["shown": ["type": "noul", "noul": Self.shown.count > 1 ? Self.shown.removeFirst() : Self.shown[0]]]
        } else if questions["writes_next"] != nil {
            // Whether their next words are to be typed: asked alongside every job, so it's kept out of
            // what the other tests count.
            let body = try! JSONSerialization.data(withJSONObject: ["model": "jev", "answers": ["writes_next": ["type": "noul", "noul": Self.writesNext]]])
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        } else if questions["landed"] != nil {
            Self.checks.append(sent)
            let landed = Self.landed.count > 1 ? Self.landed.removeFirst() : Self.landed[0]
            answer = ["landed": ["type": "choice", "choice": landed ? "worked" : "waiting", "confidence": 0.9]]
        } else {
            Self.bodies.append(sent)
            Self.headers = request.allHTTPHeaderFields ?? [:]
            // The last answer repeats.
            answer = Self.answers.count > 1 ? Self.answers.removeFirst() : Self.answers.first ?? [:]
        }
        // Like the real one, it refuses an empty list of pictures.
        let body = try! JSONSerialization.data(withJSONObject: ["model": "jev", "answers": answer, "usage": ["input_tokens": 1000, "output_tokens": 40]])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: (sent["assets"] as? [String: Any])?.isEmpty == true ? 400 : Self.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    static func answer(_ kind: String = "", sure: Double = 0.95, seen: Double = 0.97, box: [Double] = [0.4, 0.4, 0.6, 0.6], spot: Double = 0.95,
                       risky: Double = 0.01, little: Double = 0.01, app: String = "Ledger", appSure: Double = 0.99) -> [String: [String: Any]] {
        ["kind": ["type": "choice", "choice": kind, "confidence": sure], "seen": ["type": "noul", "noul": seen],
         "box": ["type": "box", "box": ["left": box[0], "top": box[1], "right": box[2], "bottom": box[3]], "confidence": spot],
         "risky": ["type": "noul", "noul": risky], "little": ["type": "noul", "noul": little],
         "app": ["type": "choice", "choice": app, "confidence": appSure]]
    }
}

@MainActor
final class PilotJevTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Self.reset()
    }

    nonisolated private static func reset() {
        StubClaude.replies = [.calls([.init(name: "done", input: "{}", own: true)])]
        StubClaude.bodies = []
        StubJev.answers = []
        StubJev.status = 200
        StubJev.writesNext = 0
        StubJev.bodies = []
        StubJev.landed = [true]
        StubJev.checks = []
        StubJev.shown = [0.95]
        StubJev.expected = []
        StubJev.meaning = [:]
        StubJev.sorted = []
    }

    private func session(_ stub: URLProtocol.Type) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [stub]
        return URLSession(configuration: configuration)
    }

    private func jev(_ desk: FakeDesk) -> PilotJev { PilotJev(client: PilotJevClient(apiKey: "secret", session: session(StubJev.self)), desk: desk) }

    private func run(_ task: String = "like it", on desk: FakeDesk, jevGoesFirst: Bool = true) async throws -> PilotOutcome {
        let brain = PilotClaudeBrain(configuration: .init(provider: PilotClaudeBrainTests.provider, modelID: "claude-sonnet-5-5", apiKey: "k", headers: []),
                                     desk: desk, client: APIClient(session: session(StubClaude.self)), jev: jev(desk), jevGoesFirst: jevGoesFirst)
        return try await brain.run(task: task, history: ["User: hi\nYou did: nothing → done"], context: desk)
    }

    private func opening() throws -> String {
        let messages = try XCTUnwrap(StubClaude.bodies.last?["messages"] as? [[String: Any]])
        return ((messages[0]["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    func testASimpleClickIsDoneWithoutClaude() async throws {
        StubJev.answers = [StubJev.answer("click")]
        let desk = FakeDesk()
        let outcome = try await run(on: desk)
        XCTAssertEqual(outcome, .done(nil))
        // The middle of the window (1920, 720 on screen) in the 1280 × 720 picture of the whole screen.
        XCTAssertEqual(desk.did, [.click(.point(CGPoint(x: 960, y: 360)), button: .left, count: 1)])
        XCTAssertEqual(StubJev.bodies.count, 1)
        XCTAssertEqual(StubJev.headers["Authorization"], "Bearer secret")
        XCTAssertEqual(StubJev.headers["TypeSafe-Danger-Zone-Images"], "true")
        let state = try XCTUnwrap(StubJev.bodies[0]["state"] as? [String: Any]), assets = try XCTUnwrap(StubJev.bodies[0]["assets"] as? [String: Any])
        XCTAssertEqual(state["user_said"] as? String, "like it")
        XCTAssertEqual(assets.keys.first, state["screen"] as? String, "the picture has to be mentioned by its name")
    }

    func testScrollingOpeningAndStrayWords() async throws {
        let middle = PilotTarget.point(CGPoint(x: 960, y: 360))
        for (answer, expected) in [
            (StubJev.answer("scroll_down", little: 0.98), [PilotCommand.scroll(.down, amount: 8, at: middle)]),
            (StubJev.answer("scroll_up"), [.scroll(.up, amount: 28, at: middle)]),
            (StubJev.answer("open_app"), [.open("Ledger")]),
            (StubJev.answer("nothing"), [])
        ] {
            StubJev.answers = [answer]
            let desk = FakeDesk()
            let outcome = try await run(on: desk)
            XCTAssertEqual(outcome, .done(nil))
            XCTAssertEqual(desk.did, expected)
        }
    }

    /// Claude starts at the same time, so it's quick when it is needed. When it isn't, nothing it
    /// wanted to do may happen, and the job before stays as it was.
    func testWhatClaudeWantedIsDroppedWhenJevDoesIt() async throws {
        let wanted = StubClaude.Reply.calls([.init(name: "key", input: #"{"text":"cmd+9"}"#), .init(name: "done", input: "{}", own: true)])
        for (answer, did) in [(StubJev.answer("open_app"), [PilotCommand.open("Ledger")]), (StubJev.answer("nothing"), [])] {
            Self.reset()
            StubJev.answers = [answer]
            StubClaude.replies = [wanted]
            let desk = FakeDesk()
            _ = try await run(on: desk)
            XCTAssertEqual(desk.did, did)
            XCTAssertTrue(desk.replies.isEmpty)
        }
        Self.reset()
        StubJev.answers = [StubJev.answer("more")]
        StubClaude.replies = [wanted]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(desk.did, [.key("cmd+9")], "and it's done once when Jev leaves it to Claude")
    }

    func testAnythingElseOrUnsureIsClaudes() async throws {
        for answer in [StubJev.answer("more"), StubJev.answer("click", sure: 0.6), StubJev.answer("click", seen: 0.3),
                       StubJev.answer("open_app", appSure: 0.4), StubJev.answer("open_app", app: "Not installed")] {
            Self.reset()
            StubJev.answers = [answer]
            let desk = FakeDesk()
            _ = try await run(on: desk)
            XCTAssertTrue(desk.did.isEmpty)
            XCTAssertEqual(StubClaude.bodies.count, 1)
            XCTAssertFalse(try opening().contains("already tried"))
        }
    }

    func testWhenJevIsDownClaudeDoesIt() async throws {
        StubJev.status = 500
        let desk = FakeDesk()
        let outcome = try await run(on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(StubClaude.bodies.count, 1)
    }

    func testAClickThatChangedNothingIsHandedOver() async throws {
        StubJev.answers = [StubJev.answer("click")]
        let desk = FakeDesk()
        desk.screenMoves = false
        _ = try await run(on: desk)
        XCTAssertEqual(desk.did.count, 1)
        XCTAssertTrue(try opening().contains("already tried"))
        XCTAssertTrue(StubJev.checks.isEmpty, "nothing moved, so there's nothing to ask")
    }

    func testAClickThatOnlyLookedBusyIsHandedOver() async throws {
        // An advert moved, so something changed, but what was clicked is still sitting there.
        StubJev.answers = [StubJev.answer("click")]
        StubJev.landed = [false]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(desk.did.count, 1, "it isn't clicked twice")
        XCTAssertTrue(try opening().contains("doesn't seem to have registered"))
    }

    func testOpeningASiteIsDoneWithoutClaude() async throws {
        StubJev.answers = [StubJev.answer("open_site", sure: 0.6)]
        let desk = FakeDesk()
        _ = try await run("Open up Example.com in a new tab.", on: desk)
        XCTAssertEqual(desk.did, [.open("example.com")])

        XCTAssertNil(PilotJev.address(in: "like it"))
        XCTAssertNil(PilotJev.address(in: "write to joe@example.com"))
        XCTAssertNil(PilotJev.address(in: "compare example.com and example.org"))
        XCTAssertEqual(PilotJev.address(in: "Go to www.example.com.au."), "www.example.com.au")
        XCTAssertFalse(String(describing: PilotJev.questions(apps: [])).contains("open_site"), "only offered when there's an address")
    }

    // MARK: Lined-up clicks

    private static func chain(_ extra: [StubClaude.Call] = []) -> StubClaude.Reply {
        .calls([.init(name: "left_click", input: #"{"coordinate":[900,100]}"#), .init(name: "click_on", input: #"{"what":"New in the menu"}"#, own: true),
                .init(name: "click_on", input: #"{"what":"Start"}"#, own: true)] + extra + [.init(name: "done", input: "{}", own: true)])
    }
    private static let finish = StubClaude.Reply.calls([.init(name: "done", input: "{}", own: true)])

    func testAWholeChainRunsInOneReplyWithEveryClickChecked() async throws {
        StubClaude.replies = [Self.chain()]
        StubJev.answers = [StubJev.answer()]
        let desk = FakeDesk()
        _ = try await run(on: desk, jevGoesFirst: false)
        XCTAssertEqual(desk.did.count, 3)
        XCTAssertEqual(StubClaude.bodies.count, 1, "one round trip")
        XCTAssertEqual(StubJev.checks.count, 3, "each click once, the last one before finishing")
        let state = try XCTUnwrap(StubJev.checks[0]["state"] as? [String: Any]), assets = try XCTUnwrap(StubJev.checks[0]["assets"] as? [String: Any])
        XCTAssertEqual(Set(assets.keys), Set([state["before"] as? String, state["after"] as? String].compactMap { $0 }))
        XCTAssertEqual(assets.count, 2)
    }

    func testNothingIsBuiltOnAClickThatMissed() async throws {
        StubClaude.replies = [Self.chain(), Self.finish]
        StubJev.answers = [StubJev.answer()]
        StubJev.landed = [false]
        let desk = FakeDesk()
        _ = try await run(on: desk, jevGoesFirst: false)
        XCTAssertEqual(desk.did.count, 1, "the other clicks never happen")
        let messages = try XCTUnwrap(StubClaude.bodies.last?["messages"] as? [[String: Any]])
        XCTAssertTrue(String(describing: messages).contains("seem to have registered"), "Claude is told why, and sees the screen")
    }

    func testAMissedClickStopsTheChainWithoutJevToo() async throws {
        StubClaude.replies = [.calls((1...5).map { .init(name: "left_click", input: "{\"coordinate\":[\(700 + $0 * 100),100]}") }), Self.finish]
        let desk = FakeDesk()
        desk.screenMoves = false
        let brain = PilotClaudeBrain(configuration: .init(provider: PilotClaudeBrainTests.provider, modelID: "claude-sonnet-5-5", apiKey: "k", headers: []),
                                     desk: desk, client: APIClient(session: session(StubClaude.self)))
        _ = try await brain.run(task: "x", history: [], context: desk)
        XCTAssertEqual(desk.did.count, 1)
    }

    func testClicksByCoordinatesAreCheckedWhileTheNextOneRuns() async throws {
        StubClaude.replies = [.calls((1...5).map { .init(name: "left_click", input: "{\"coordinate\":[\(700 + $0 * 100),100]}") }), Self.finish]
        StubJev.landed = [false]
        let desk = FakeDesk()
        _ = try await run(on: desk, jevGoesFirst: false)
        XCTAssertEqual(desk.did.count, 2, "at most one click is wasted, never four")
    }

    func testFinishingIsOnlyQuestionedSoOften() async throws {
        let clickAndFinish = StubClaude.Reply.calls([.init(name: "left_click", input: #"{"coordinate":[900,100]}"#), .init(name: "done", input: "{}", own: true)])
        StubClaude.replies = Array(repeating: clickAndFinish, count: 5)
        StubJev.landed = [false]
        let desk = FakeDesk()
        let outcome = try await run(on: desk, jevGoesFirst: false)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(StubClaude.bodies.count, 3, "a wrong doubt can't keep a request going")
    }

    func testRiskyClicksPauseOnceFirst() async throws {
        StubJev.answers = [StubJev.answer("click", risky: 0.9)]
        var desk = FakeDesk()
        _ = try await run("send it", on: desk)
        XCTAssertEqual(desk.did.first, .confirm("send it"))
        XCTAssertEqual(desk.did.count, 2)
        XCTAssertEqual(desk.checks, [true, false])

        desk = FakeDesk()
        desk.failing = [PilotCommand.confirm("send it").summary]
        _ = try await run("send it", on: desk)
        XCTAssertEqual(desk.did.count, 1, "stopped during the pause: nothing is clicked")
    }

    func testAnUnsureSpotGetsACloserLook() async throws {
        // Top right corner, unsure; then the middle of the close-up.
        StubJev.answers = [StubJev.answer("click", box: [0.9, 0.0, 1.0, 0.1], spot: 0.5), StubJev.answer(box: [0.25, 0.25, 0.75, 0.75], spot: 0.3)]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(StubJev.bodies.count, 2)
        // The close-up is the window's top right quarter, so its middle is (2240, 360) on screen.
        XCTAssertEqual(desk.did, [.click(.point(CGPoint(x: 1120, y: 180)), button: .left, count: 1)])
    }

    /// "Type this in for me": Claude asks what to type, and dictation starts instead of the question.
    func testTypeThisInForMeStartsDictationInsteadOfAsking() async throws {
        StubJev.writesNext = 0.97
        StubClaude.replies = [.calls([.init(name: "done", input: #"{"message":"What should I type?"}"#, own: true)])]
        let desk = FakeDesk()
        let outcome = try await run("type this in for me", on: desk, jevGoesFirst: false)
        XCTAssertNotNil(desk.dictation, "dictation started")
        XCTAssertEqual(outcome, .done(nil))
    }

    func testAJobThatDoesntAskForTypingDoesntStartDictation() async throws {
        StubJev.writesNext = 0.01
        StubClaude.replies = [.calls([.init(name: "done", input: #"{"message":"What should I type?"}"#, own: true)])]
        let desk = FakeDesk()
        _ = try await run("open notes", on: desk, jevGoesFirst: false)
        XCTAssertNil(desk.dictation)
    }

    func testAnswersToPilotsQuestionsSkipTheReflex() async throws {
        StubJev.answers = [StubJev.answer("nothing")]
        _ = try await run("yes", on: FakeDesk(), jevGoesFirst: false)
        XCTAssertTrue(StubJev.bodies.isEmpty)
        XCTAssertEqual(StubClaude.bodies.count, 1)
    }

    func testClaudeCanClickWhatIsNotOnScreenYet() async throws {
        StubClaude.replies = [.calls([.init(name: "open", input: #"{"target":"Paper"}"#, own: true), .init(name: "click_on", input: #"{"what":"the New button"}"#, own: true), .init(name: "done", input: "{}", own: true)])]
        StubJev.answers = [StubJev.answer(seen: 0.02), StubJev.answer(seen: 0.1), StubJev.answer(seen: 0.98)]
        let desk = FakeDesk()
        _ = try await run(on: desk, jevGoesFirst: false)
        // Three looks for the button, then one at the end: `done` came straight after acting, unseen.
        XCTAssertEqual(StubJev.bodies.count, 4, "it keeps looking until the thing is there")
        XCTAssertEqual(desk.did, [.open("Paper"), .click(.point(CGPoint(x: 960, y: 360)), button: .left, count: 1)])
        XCTAssertEqual(StubClaude.bodies.count, 1, "one round trip")
        let tools = try XCTUnwrap(StubClaude.bodies[0]["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["name"] as? String == "click_on" })
    }

    func testClaudeIsToldWhenItNeverAppears() async throws {
        StubJev.answers = [StubJev.answer(seen: 0.02)]
        let found = try await jev(FakeDesk()).find("the moon", patience: .milliseconds(300))
        XCTAssertEqual(found, .absent)

        StubJev.status = 500
        StubClaude.replies = [.calls([.init(name: "click_on", input: #"{"what":"Save"}"#, own: true), .init(name: "key", input: #"{"text":"Return"}"#)]), .calls([.init(name: "done", input: "{}", own: true)])]
        let desk = FakeDesk()
        _ = try await run(on: desk, jevGoesFirst: false)
        XCTAssertTrue(desk.did.isEmpty, "nothing after it runs either")
        XCTAssertEqual(StubClaude.bodies.count, 2)
    }

    func testTheWorkingAreaIncludesOpenMenusAndDialogs() {
        let main = CGRect(x: 100, y: 100, width: 800, height: 600)
        let menu = CGRect(x: 850, y: 120, width: 200, height: 300), popup = CGRect(x: 300, y: 300, width: 200, height: 100), small = CGRect(x: 300, y: 200, width: 400, height: 300)
        XCTAssertEqual(PilotWindows.frontArea(of: [(menu, 101, 1, ""), (main, 0, 1, "Main")]), CGRect(x: 100, y: 100, width: 950, height: 600))
        XCTAssertEqual(PilotWindows.frontArea(of: [(popup, 0, 1, ""), (main, 0, 1, "Main"), (CGRect(x: 0, y: 0, width: 790, height: 590), 0, 1, "Other")]), main, "a window behind it doesn't count")
        XCTAssertEqual(PilotWindows.frontArea(of: [(small, 0, 1, "Holiday photos"), (main, 0, 1, "Big one behind it")]), small, "seen on 17 December: the bigger window behind was looked at")
        XCTAssertNil(PilotWindows.frontArea(of: []))
    }

    func testNothingSentToJevNamesAnAppOrASite() throws {
        let sent = String(decoding: try JSONSerialization.data(withJSONObject: [PilotJev.questions(apps: [], site: true), PilotJev.sameJob, PilotJev.sends, PilotJev.aboutTheText, PilotJev.landed, PilotJev.shown, PilotJev.aboutNewWords, PilotJev.goalReached, PilotJev.closesMessage]), as: UTF8.self).lowercased() + (PilotClaudeBrain.clickOn.description + PilotClaudeBrain.expect.description).lowercased()
        for name in ["safari", "chrome", "finder", "youtube", "google", "gmail", "spotlight", "slack", "chess", ".com"] { XCTAssertFalse(sent.contains(name), name) }
    }

    // MARK: Real answers

    /// The real Jev on saved screens, through the same code Pilot uses. Off unless it's given a key:
    /// `TEST_RUNNER_JEV_KEY_FILE=… xcodebuild test …`. Nothing is clicked.
    func testRealJevOnSavedScreens() async throws {
        guard let path = ProcessInfo.processInfo.environment["JEV_KEY_FILE"], let key = try? String(contentsOfFile: path, encoding: .utf8) else { throw XCTSkip("needs a key") }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Skyfall/Jev Test")
        struct Case: Decodable { var image: String; var window: [CGFloat]; var say: String; var targets: [[CGFloat]] }
        let cases = try JSONDecoder().decode([String: [Case]].self, from: Data(contentsOf: folder.appendingPathComponent("cases.json")))["cases"]!
        func rect(_ v: [CGFloat]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
        var right = 0, wrong = 0, failed = 0, missed = 0, held = 0, times: [Int] = [], lines: [String] = []
        for item in cases {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: folder.appendingPathComponent(item.image)))?.cgImage)
            let desk = FakeDesk()
            desk.window = PilotFrame(image: image, capturedAt: Date(), sequence: 1, displayID: 1, displayBounds: CGRect(x: 0, y: 0, width: image.width, height: image.height)).cropped(to: rect(item.window))
            let began = ContinuousClock.now
            let decision: PilotJev.Decision
            do {
                decision = try await PilotJev(client: PilotJevClient(apiKey: key), desk: desk).decide(item.say, earlier: [], step: 1)
            } catch {
                failed += 1
                lines.append("NO ANSWER after \((ContinuousClock.now - began).milliseconds) ms \(item.say): \(error.localizedDescription)")
                continue
            }
            let ms = (ContinuousClock.now - began).milliseconds
            times.append(ms)
            var mark = "to Claude"
            if case .click(let click, _) = decision {
                if item.targets.contains(where: { rect($0).contains(click.point) }) { right += 1; mark = "RIGHT" } else { wrong += 1; mark = "WRONG" }
            } else if decision != .think {
                wrong += 1; mark = "WRONG \(decision)"
            } else if item.targets.isEmpty { held += 1 } else { missed += 1 }
            lines.append("\(mark) \(ms) ms \(item.say)")
        }
        times.sort()
        lines.append("right \(right), wrong \(wrong), left to Claude though it was one click \(missed), rightly left \(held), no answer \(failed), of \(cases.count); median \(times[times.count / 2]) ms, slowest \(times.last!) ms")
        try lines.joined(separator: "\n").write(to: folder.appendingPathComponent("pilot-code-results.txt"), atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(right, wrong * 8)
    }

    /// The same for telling clicks that registered from ones that didn't.
    func testRealJevOnClicksThatLandedAndMissed() async throws {
        guard let path = ProcessInfo.processInfo.environment["JEV_KEY_FILE"], let key = try? String(contentsOfFile: path, encoding: .utf8) else { throw XCTSkip("needs a key") }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Skyfall/Jev Test/pairs")
        struct Pair: Decodable { var before: String; var after: String; var point: [CGFloat]; var landed: Bool }
        let pairs = try JSONDecoder().decode([Pair].self, from: Data(contentsOf: folder.appendingPathComponent("pairs.json")))
        func window(_ name: String) throws -> PilotFrame {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: folder.appendingPathComponent(name)))?.cgImage)
            return PilotFrame(image: image, capturedAt: Date(), sequence: 1, displayID: 1, displayBounds: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let jev = PilotJev(client: PilotJevClient(apiKey: key), desk: FakeDesk())
        var doubted: [String] = [], believed: [String] = [], times: [Int] = []
        for pair in pairs {
            let click = PilotClick(point: CGPoint(x: pair.point[0], y: pair.point[1]), window: try window(pair.before)), after = try window(pair.after)
            let began = ContinuousClock.now
            let landed = try await jev.landed(click, now: after)
            times.append((ContinuousClock.now - began).milliseconds)
            if pair.landed, !landed { doubted.append(pair.after) }
            if !pair.landed, landed { believed.append(pair.after) }
        }
        times.sort()
        try "of \(pairs.count): worked but doubted \(doubted); missed but believed \(believed); median \(times[times.count / 2]) ms, slowest \(times.last!) ms"
            .write(to: folder.appendingPathComponent("pilot-code-results.txt"), atomically: true, encoding: .utf8)
        XCTAssertLessThanOrEqual(doubted.count + believed.count, 8)
    }
}
