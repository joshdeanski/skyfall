import XCTest
@testable import Skyfall

/// Plays back Anthropic-style streamed replies and keeps every request body.
final class StubClaude: URLProtocol, @unchecked Sendable {
    struct Call { var name: String; var input: String; var own = false }
    enum Reply { case calls([Call], stop: String = "tool_use"); case text(String); case status(Int) }
    nonisolated(unsafe) static var replies: [Reply] = []
    nonisolated(unsafe) static var bodies: [[String: Any]] = []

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
        Self.bodies.append((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        var events: [[String: Any]] = [["type": "message_start", "message": ["usage": ["input_tokens": 50, "cache_read_input_tokens": 900]]]]
        var status = 200
        switch Self.replies.isEmpty ? .text("") : Self.replies.removeFirst() {
        case .status(let code): status = code
        case .text(let text):
            events.append(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]])
            events.append(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]])
            events.append(["type": "content_block_stop", "index": 0])
            events.append(["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]])
        case .calls(let calls, let stop):
            for (index, call) in calls.enumerated() {
                var block: [String: Any] = ["type": "tool_use", "id": "toolu_\(Self.bodies.count)_\(index)", "name": call.name, "input": [String: Any]()]
                if !call.own { block["toolset_name"] = "computer" }
                events.append(["type": "content_block_start", "index": index, "content_block": block])
                events.append(["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": call.input]])
                events.append(["type": "content_block_stop", "index": index])
            }
            events.append(["type": "message_delta", "delta": ["stop_reason": stop], "usage": ["output_tokens": 5]])
        }
        events.append(["type": "message_stop"])
        let body = status == 200
            ? events.map { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n\n" }.joined()
            : #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        let type = status == 200 ? "text/event-stream" : "application/json"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A pretend Mac: records what it was told to do.
@MainActor
final class FakeDesk: PilotDesk {
    var did: [PilotCommand] = []
    var held: [UInt64] = []
    var checks: [Bool] = []
    var failing: Set<String> = []
    var pictures = 0
    var screenMoves = true
    var replies: [String] = []
    var steering: [String] = []
    /// Words that arrive right after the first action.
    var saidAfterFirstAction: String?
    var pausesBeforeRisks = true
    let frame = PilotEncodedFrame(jpeg: Data([0xFF, 0xD8, 0xFF]), pixelSize: CGSize(width: 1280, height: 720), displayBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), capturedAt: Date(), sequence: 1)

    func screenshot() async throws -> (frame: PilotEncodedFrame, changed: Bool) { pictures += 1; return (frame, screenMoves) }
    func closeUp(_ region: CGRect, of frame: PilotEncodedFrame) async -> Data? { Data([1, 2, 3]) }
    var hasReacted: Bool { screenMoves }
    let appNames = ["Ledger", "Paper"]
    /// The window is the right half of the screen. One pixel is one point.
    func frontWindow() async throws -> PilotFrame { window }
    func workspace() async throws -> PilotFrame { window }
    func aim(at point: CGPoint) {}
    func place(for move: PilotWindowMove, little: Bool) -> (app: String, area: CGRect)? { (inFront, move.frame(of: window.displayBounds, in: CGRect(x: 0, y: 0, width: 2560, height: 1440), little: little)) }
    var goesOnWithJob: Bool?
    func drawingsSettled() async -> [String] { [] }
    var window = PilotFrame(image: blank(CGSize(width: 1280, height: 1440)), capturedAt: Date(), sequence: 1, displayID: 1, displayBounds: CGRect(x: 1280, y: 0, width: 1280, height: 1440))
    static func blank(_ size: CGSize) -> CGImage {
        CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!.makeImage()!
    }
    func surroundings() -> String { "Installed apps: Paper, Ledger." }
    var windows = "", menus: [String: String] = [:]
    func news(since known: PilotSituation) async -> (text: String?, situation: PilotSituation) {
        var known = known
        return (known.news(windows: windows, app: inFront, menus: menus[inFront] ?? ""), known)
    }
    var dictation: PilotScribe.Setup?
    func takeDictation(_ setup: PilotScribe.Setup) { dictation = setup }
    var dictating: String?
    func perform(_ command: PilotCommand, modifiers: CGEventFlags, frame: PilotEncodedFrame, checked: Bool) async -> PilotCommandResult {
        did.append(command)
        held.append(modifiers.rawValue)
        checks.append(checked)
        if let words = saidAfterFirstAction { steering.append(words); saidAfterFirstAction = nil }
        await whenActing(did.count)
        let fails = failing.contains(command.summary)
        return PilotCommandResult(command: command, succeeded: !fails, detail: fails ? "It broke." : nil, milliseconds: 1)
    }
    func setThinking(_ thinking: Bool) {}
    func record(_ timing: PilotTurnTiming) {}
    func reply(_ text: String) { replies.append(text) }
    /// What the words mean: a rethink unless a test says otherwise.
    var wordsCanWait = false
    /// With this set, what the user says goes through the real app instead of this fake.
    var app: PilotController?
    var whenActing: (Int) async -> Void = { _ in }
    var hasNewWords: Bool { app?.hasNewWords ?? !steering.isEmpty }
    var mustRethink: Bool { app?.mustRethink ?? (!steering.isEmpty && !wordsCanWait) }
    func clearToAct() async { await app?.clearToAct() }
    func wordsSorted() async { await app?.wordsSorted() }
    func takeSteering() -> [String] {
        if let app { return app.takeSteering() }
        defer { steering = [] }
        return steering
    }
    var used: [(usage: TokenUsage, model: String)] = []
    func recordUsage(_ usage: TokenUsage, model: String) { used.append((usage, model)) }
    var inFront = "Paper"
    /// The app `frontAppName` gives, for what's kept per app. Empty unless a test sets it.
    var appName = ""
    func frontAppName() -> String { appName }
    var typed = false
    var requestWasTyped: Bool { typed }
    var alsoHeard: String?
}

@MainActor
final class PilotClaudeBrainTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubClaude.replies = []
        StubClaude.bodies = []
    }

    static let provider = Provider(id: UUID(), kind: .custom, name: "Stub", baseURL: "http://stub.local/v1", apiFormat: .anthropic, reasoningStyle: .none)

    private func run(_ task: String = "do it", on desk: FakeDesk, model: String = "claude-sonnet-5-5") async throws -> PilotOutcome {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubClaude.self]
        let brain = PilotClaudeBrain(configuration: .init(provider: Self.provider, modelID: model, apiKey: "k", headers: []),
                                     desk: desk, client: APIClient(session: URLSession(configuration: configuration)))
        return try await brain.run(task: task, history: [], context: desk)
    }

    private func content(_ body: [String: Any], _ index: Int) -> [[String: Any]] {
        let messages = body["messages"] as? [[String: Any]] ?? []
        return messages.indices.contains(index) ? messages[index]["content"] as? [[String: Any]] ?? [] : []
    }

    private func hasImage(_ block: [String: Any]) -> Bool {
        (block["content"] as? [[String: Any]])?.contains { $0["type"] as? String == "image" } ?? false
    }

    func testRunsSeveralActionsFromOneReplyAndFinishesWithoutAnotherLook() async throws {
        StubClaude.replies = [.calls([
            .init(name: "open", input: #"{"target":"Paper"}"#, own: true),
            .init(name: "left_click", input: #"{"coordinate":[640,60],"text":"shift"}"#),
            .init(name: "type", input: #"{"text":"hello"}"#),
            .init(name: "key", input: #"{"text":"Return"}"#),
            .init(name: "done", input: "{}", own: true)
        ])]
        let desk = FakeDesk()
        let outcome = try await run("open paper and say hello", on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(desk.did, [.open("Paper"), .click(.point(CGPoint(x: 640, y: 60)), button: .left, count: 1), .type("hello", into: nil), .key("Return")])
        XCTAssertEqual(desk.held[1], CGEventFlags.maskShift.rawValue)
        XCTAssertEqual(StubClaude.bodies.count, 1, "one round trip for the whole job")
        XCTAssertEqual(desk.pictures, 1)
        XCTAssertTrue(desk.replies.isEmpty)

        let body = StubClaude.bodies[0]
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual(tools[0]["type"] as? String, "computer_toolset_20260801")
        XCTAssertNil(tools[0]["name"], "the toolset entry takes no name")
        XCTAssertEqual((tools[0]["configs"] as? [String: Any])?.count, 5)
        XCTAssertEqual(tools.dropFirst().compactMap { $0["name"] as? String }, ["open", "drag_path", "confirm", "menu", "place_window", "wait_exactly", "let_them_read", "draw", "erase", "remember", "done"])
        // No thinking before acting unless the job struggles or has a goal (PilotJobMemory.thinks).
        XCTAssertEqual((body["thinking"] as? [String: String])?["type"], "between_tools")
        XCTAssertNil((body["output_config"] as? [String: String])?["effort"])
        let first = content(body, 0)
        XCTAssertEqual(first.map { $0["type"] as? String }, ["text", "image"], "the words come before the picture")
        XCTAssertTrue((first[0]["text"] as? String ?? "").contains("Installed apps: Paper"))
    }

    func testEveryResultNamesTheToolsetAndTheLastOneCarriesTheNewScreen() async throws {
        StubClaude.replies = [
            .calls([.init(name: "left_click", input: #"{"coordinate":[1,2]}"#), .init(name: "open", input: #"{"target":"a.com"}"#, own: true), .init(name: "key", input: #"{"text":"cmd+t"}"#)]),
            .calls([.init(name: "done", input: "{}", own: true)])
        ]
        let desk = FakeDesk()
        desk.screenMoves = false
        _ = try await run(on: desk)
        let body = StubClaude.bodies[1]
        let calls = content(body, 1), results = content(body, 2)
        XCTAssertEqual(calls.map { $0["toolset_name"] as? String }, ["computer", nil, "computer"])
        XCTAssertEqual(results.map { $0["type"] as? String }, ["tool_result", "tool_result", "tool_result"])
        XCTAssertEqual(results.map { $0["tool_use_id"] as? String }, calls.map { $0["id"] as? String })
        XCTAssertEqual(results.map { $0["toolset_name"] as? String }, ["computer", nil, "computer"])
        XCTAssertEqual(results.map(hasImage), [false, false, true])
        let note = (results[2]["content"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertEqual(note, "OK The screen hasn't changed since.")
        XCTAssertNotNil(results[2]["cache_control"])
        XCTAssertNotNil(content(body, 0).last?["cache_control"], "the previous turn's end stays marked, so it's read from cache")
    }

    func testMenusAndWindowsAreToldOnceAndAgainWhenTheyChange() async throws {
        StubClaude.replies = [.calls([.init(name: "open", input: #"{"target":"Ledger"}"#, own: true)]), .calls([.init(name: "key", input: #"{"text":"cmd+1"}"#)]), .calls([.init(name: "done", input: "{}", own: true)])]
        let desk = FakeDesk()
        desk.windows = "Windows: one."
        desk.menus = ["Paper": "Edit: Copy cmd+c", "Ledger": "Rows: Add cmd+r"]
        desk.whenActing = { if $0 == 1 { desk.inFront = "Ledger" } }
        _ = try await run(on: desk)
        let first = content(StubClaude.bodies[0], 0)[0]["text"] as? String ?? "", all = String(describing: StubClaude.bodies[2]["messages"] ?? "")
        XCTAssertTrue(first.contains("Windows: one.") && first.contains("Edit: Copy cmd+c"))
        XCTAssertTrue(String(describing: StubClaude.bodies[1]["messages"] ?? "").contains("Rows: Add cmd+r"), "the next app's menus come with its first picture")
        for text in ["Windows: one.", "Edit: Copy", "Rows: Add"] { XCTAssertEqual(all.components(separatedBy: text).count, 2, text) }
    }

    func testAFailureStopsTheBatchAndIsExplained() async throws {
        StubClaude.replies = [
            .calls([.init(name: "left_click", input: #"{"coordinate":[1,2]}"#), .init(name: "key", input: #"{"text":"cmd+s"}"#), .init(name: "type", input: #"{"text":"x"}"#), .init(name: "done", input: "{}", own: true)]),
            .calls([.init(name: "done", input: "{}", own: true)])
        ]
        let desk = FakeDesk()
        desk.failing = ["key cmd+s"]
        let outcome = try await run(on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(desk.did.count, 2, "nothing after the failure runs")
        let results = content(StubClaude.bodies[1], 2)
        XCTAssertEqual(results.prefix(4).map { $0["content"] as? String }, ["OK", "It broke.", PilotClaudeBrain.skipped, PilotClaudeBrain.skipped])
        XCTAssertEqual(results.prefix(4).map { $0["is_error"] as? Bool }, [nil, true, true, true])
        XCTAssertEqual(results.last?["type"] as? String, "image", "a failed result can't hold a picture, so it follows")
    }

    func testNewWordsStopTheRestAndReachTheNextRequest() async throws {
        StubClaude.replies = [
            .calls([.init(name: "left_click", input: #"{"coordinate":[1,2]}"#), .init(name: "type", input: #"{"text":"x"}"#), .init(name: "done", input: "{}", own: true)]),
            .calls([.init(name: "done", input: "{}", own: true)])
        ]
        let desk = FakeDesk()
        desk.saidAfterFirstAction = "no, the blue one"
        _ = try await run(on: desk)
        XCTAssertEqual(desk.did.count, 1)
        let results = content(StubClaude.bodies[1], 2)
        XCTAssertEqual(results[1]["content"] as? String, PilotClaudeBrain.interrupted)
        XCTAssertEqual(results.last?["text"] as? String, "The user just said: no, the blue one")
    }

    func testStepsWrittenOutAsWordsAreTakenAndNeverShown() async throws {
        StubClaude.replies = [
            .text("<invoke name=\"key\">\n<parameter name=\"text\">1</parameter>\n</invoke>\n<invoke name=\"left_click\">\n<parameter name=\"coordinate\">[427, 463]</parameter>\n</invoke>"),
            .calls([.init(name: "done", input: #"{"message":"Both done."}"#, own: true)])
        ]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(desk.did, [.key("1"), .click(.point(CGPoint(x: 427, y: 463)), button: .left, count: 1)])
        XCTAssertFalse(desk.replies.contains { $0.contains("invoke") })
        // Kept as steps taken, not as words Claude would copy.
        let kept = content(StubClaude.bodies[1], 1)
        XCTAssertEqual(kept.map { $0["type"] as? String }, ["tool_use", "tool_use"])
        XCTAssertEqual(kept.map { $0["toolset_name"] as? String }, ["computer", "computer"])
        XCTAssertEqual(content(StubClaude.bodies[1], 2).filter { $0["type"] as? String == "tool_result" }.count, 2)
    }

    func testAWrittenOutStepIsNeverTheAnswer() async throws {
        StubClaude.replies = [
            .text("<invoke name=\"expect\">\n<parameter name=\"what\">A results page</parameter>\n<parameter name=\"within\">1</parameter>\n</invoke>"),
            .calls([.init(name: "done", input: "{}", own: true)])
        ]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertFalse(desk.replies.contains { $0.contains("invoke") })
        XCTAssertGreaterThanOrEqual(StubClaude.bodies.count, 2, "the step was taken, and Claude asked again")
    }

    func testAnEmptyReplyIsAskedAgainNotTakenAsTheEnd() async throws {
        StubClaude.replies = [.text(""), .calls([.init(name: "done", input: #"{"message":"All done."}"#, own: true)])]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(StubClaude.bodies.count, 2, "asked again")
        XCTAssertTrue(desk.replies.contains("All done."))
        let again = String(decoding: try JSONSerialization.data(withJSONObject: StubClaude.bodies[1]), as: UTF8.self)
        XCTAssertTrue(again.contains("no steps in it and no words"))
    }

    func testReadsStepsWrittenOutInAnyForm() throws {
        XCTAssertNil(PilotClaudeBrain.writtenCalls(in: "All done, the file is saved."))
        let text = """
        Now the next one.
        <function_calls>
        <invoke name="wait"><parameter name="duration">3</parameter></invoke>
        <antml:invoke name="right_click">
        <antml:parameter name="coordinate">[10, 20]</antml:parameter>
        </antml:invoke>
        <invoke name="look" />
        </function_calls>
        """
        let read = try XCTUnwrap(PilotClaudeBrain.writtenCalls(in: text))
        XCTAssertEqual(read.rest, "Now the next one.")
        XCTAssertEqual(read.calls.map(\.name), ["wait", "right_click", "look"])
        XCTAssertEqual(read.calls.map(\.toolset), ["computer", "computer", nil])
        XCTAssertEqual(try PilotClaudeAction.read(read.calls[0]).get(), .run(.wait(milliseconds: 3000), modifiers: []))
        XCTAssertEqual(try PilotClaudeAction.read(read.calls[1]).get(), .run(.click(.point(CGPoint(x: 10, y: 20)), button: .right, count: 1), modifiers: []))
        // Cut off before its end, a step is still read.
        let cut = try XCTUnwrap(PilotClaudeBrain.writtenCalls(in: "<invoke name=\"remember\">\n<parameter name=\"text\">Row 12 of 40"))
        XCTAssertEqual(cut.calls.map(\.name), ["remember"])
        XCTAssertEqual(try PilotClaudeAction.read(cut.calls[0]).get(), .remember("Row 12 of 40"))
        XCTAssertEqual(cut.rest, "")
    }

    func testAnswersQuestionsAndAsks() async throws {
        StubClaude.replies = [.calls([.init(name: "done", input: #"{"message":"Three unread."}"#, own: true)])]
        var desk = FakeDesk()
        var outcome = try await run(on: desk)
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(desk.replies, ["Three unread."])

        StubClaude.replies = [.text("Which account?")]
        desk = FakeDesk()
        outcome = try await run(on: desk)
        XCTAssertEqual(outcome, .asked("Which account?"))
        XCTAssertTrue(desk.replies.isEmpty)
    }

    func testOnlyOnePauseForAConfirmedAction() async throws {
        StubClaude.replies = [.calls([
            .init(name: "left_click", input: #"{"coordinate":[1,1]}"#), .init(name: "confirm", input: #"{"about":"Send it"}"#, own: true),
            .init(name: "left_click", input: #"{"coordinate":[2,2]}"#), .init(name: "done", input: "{}", own: true)
        ])]
        let desk = FakeDesk()
        _ = try await run(on: desk)
        XCTAssertEqual(desk.checks, [true, true, false])
    }

    func testBusyServerIsTriedAgainAndRefusalsAreSaid() async throws {
        StubClaude.replies = [.status(529), .calls([.init(name: "done", input: "{}", own: true)])]
        var outcome = try await run(on: FakeDesk())
        XCTAssertEqual(outcome, .done(nil))
        XCTAssertEqual(StubClaude.bodies.count, 2)

        StubClaude.replies = [.calls([], stop: "refusal")]
        outcome = try await run(on: FakeDesk())
        XCTAssertEqual(outcome, .failed("Claude declined to do this one."))

        StubClaude.bodies = []
        StubClaude.replies = [.status(400)]
        outcome = try await run(on: FakeDesk())
        guard case .failed = outcome else { return XCTFail("a bad request is reported") }
        XCTAssertEqual(StubClaude.bodies.count, 1, "and not repeated")
    }

    func testLongRunsKeepUploadsSmall() async throws {
        StubClaude.replies = Array(repeating: .calls([.init(name: "key", input: #"{"text":"Down"}"#)]), count: 25) + [.calls([.init(name: "done", input: "{}", own: true)])]
        _ = try await run(on: FakeDesk())
        XCTAssertEqual(StubClaude.bodies.count, 26)
        for body in StubClaude.bodies {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            XCTAssertLessThanOrEqual(text.components(separatedBy: "\"base64\"").count - 1, PilotClaudeBrain.mostScreens)
            XCTAssertLessThanOrEqual(text.components(separatedBy: "cache_control").count - 1, 4, "Anthropic allows four")
        }
    }

    /// Told not to think at all, Claude explains itself first and starts almost a second later.
    /// A job doesn't think before acting at first: thinking was most of each step's wait.
    func testClaudeDoesNotThinkUntilItHasTo() async throws {
        StubClaude.replies = [.calls([.init(name: "done", input: "{}", own: true)])]
        _ = try await run(on: FakeDesk())
        XCTAssertEqual((StubClaude.bodies[0]["thinking"] as? [String: String])?["type"], "between_tools")
        XCTAssertNil((StubClaude.bodies[0]["output_config"] as? [String: String])?["effort"])
        XCTAssertEqual((PilotClaudeBrain.thinking.fields(for: "claude-sonnet-5-5")["thinking"] as? [String: String])?["type"], "adaptive")
        XCTAssertEqual((AnthropicThinking.off.fields(for: "claude-sonnet-5-5")["thinking"] as? [String: String])?["type"], "between_tools")
        XCTAssertEqual((AnthropicThinking.off.fields(for: "claude-haiku-5-5")["thinking"] as? [String: String])?["type"], "disabled")
    }

    /// Seen on 17 December: coordinates and durations that came as text were refused.
    func testNumbersThatComeAsTextAreRead() {
        func read(_ name: String, _ input: String) -> PilotClaudeAction? { try? PilotClaudeAction.read(APIToolCall(id: "1", name: name, arguments: input, toolset: "computer")).get() }
        XCTAssertEqual(read("left_click", #"{"coordinate": "[1044, 64]"}"#), .run(.click(.point(CGPoint(x: 1044, y: 64)), button: .left, count: 1), modifiers: []))
        XCTAssertEqual(read("left_click", #"{"coordinate": ["10", "20"]}"#), .run(.click(.point(CGPoint(x: 10, y: 20)), button: .left, count: 1), modifiers: []))
        XCTAssertEqual(read("wait", #"{"duration": "3"}"#), .run(.wait(milliseconds: 3000), modifiers: []))
    }

    /// A site can have a window of its own, for windows side by side. An app is only opened.
    func testASiteCanOpenInAWindowOfItsOwn() {
        func read(_ input: String) -> PilotClaudeAction? { try? PilotClaudeAction.read(APIToolCall(id: "1", name: "open", arguments: input)).get() }
        XCTAssertEqual(read(#"{"target": "play2048.co", "new_window": true}"#), .run(.openWindow("play2048.co"), modifiers: []))
        XCTAssertEqual(read(#"{"target": "play2048.co", "new_window": "true"}"#), .run(.openWindow("play2048.co"), modifiers: []))
        XCTAssertEqual(read(#"{"target": "play2048.co"}"#), .run(.open("play2048.co"), modifiers: []))
        XCTAssertEqual(read(#"{"target": "Notes", "new_window": true}"#), .run(.open("Notes"), modifiers: []))
        XCTAssertEqual(PilotCommand.openWindow("chess.com").summary, "open in a new window chess.com")
    }
}
