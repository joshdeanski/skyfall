import XCTest
@testable import Skyfall

final class PilotClaudeCodeTests: XCTestCase {
    func testParsesClaudeCodeStreamEvents() {
        XCTAssertEqual(PilotClaudeCodeProcess.parse(Data(#"{"type":"system","subtype":"init","model":"claude-haiku-5-5"}"#.utf8)), .ready)
        XCTAssertEqual(PilotClaudeCodeProcess.parse(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"CALL done {}\n"}}}"#.utf8)), .text("CALL done {}\n"))
        XCTAssertNil(PilotClaudeCodeProcess.parse(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hmm"}}}"#.utf8)))
        XCTAssertEqual(PilotClaudeCodeProcess.parse(Data(#"{"type":"result","subtype":"success","is_error":false,"result":"done"}"#.utf8)), .result(error: nil))
        XCTAssertEqual(PilotClaudeCodeProcess.parse(Data(#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#.utf8)),
                       .result(error: "Claude Code isn't signed in. Run `claude` in Terminal once and sign in, then try again."))
        XCTAssertNil(PilotClaudeCodeProcess.parse(Data("not json".utf8)))
    }

    func testRunsWithoutToolsOrSessionFiles() {
        let arguments = PilotClaudeCodeProcess.arguments(model: "claude-sonnet-5-5", systemPrompt: "sys", effort: "low")
        XCTAssertTrue(arguments.contains("--no-session-persistence"))
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--tools")! + 1], "")
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--model")! + 1], "claude-sonnet-5-5")
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--effort")! + 1], "low")
        XCTAssertFalse(arguments.contains("--bare"), "bare mode would skip the user's sign-in")
    }

    func testCallLinesBecomeToolCallsAsTheyArrive() {
        var calls = PilotClaudeCodeCalls()
        XCTAssertTrue(calls.read("CALL left_cl").isEmpty)
        let first = calls.read(#"ick {"coordinate": [10, 20]}"# + "\n- `CALL type {\"text\": \"hi\"}`\n")
        XCTAssertEqual(first.count, 2)
        guard case .toolCalls(let a) = first[0], case .toolCalls(let b) = first[1] else { return XCTFail("expected calls") }
        XCTAssertEqual(a.first?.name, "left_click")
        XCTAssertEqual(a.first?.arguments, #"{"coordinate": [10, 20]}"#)
        XCTAssertEqual(b.first?.name, "type")
        XCTAssertEqual(b.first?.arguments, #"{"text": "hi"}"#)
        XCTAssertNotEqual(a.first?.id, b.first?.id)
        XCTAssertEqual(calls.read("Some words\n"), [.text("Some words\n")])
        XCTAssertTrue(calls.read("CALL done").isEmpty)
        guard case .toolCalls(let done)? = calls.end().first else { return XCTFail("expected done") }
        XCTAssertEqual(done.first?.name, "done")
        XCTAssertEqual(done.first?.arguments, "{}")
    }

    func testACallsJSONMaySpanLines() {
        var calls = PilotClaudeCodeCalls()
        XCTAssertTrue(calls.read("CALL draw {\"shape\": \"list\",\n").isEmpty)
        let events = calls.read("\"items\": [\"a\"]}\n")
        guard case .toolCalls(let draw)? = events.first else { return XCTFail("expected draw") }
        XCTAssertEqual(draw.first?.name, "draw")
        guard case .success(.run(.mark, _)) = PilotClaudeAction.read(draw[0]) else { return XCTFail("the list should read") }
    }

    func testComputerActionsReadWithoutAToolset() {
        let call = APIToolCall(id: "1", name: "left_click", arguments: #"{"coordinate": [10, 20]}"#)
        guard case .success(.run(.click, _)) = PilotClaudeAction.read(call) else { return XCTFail("a click without a toolset should still read") }
    }

    func testOnlyWhatsNewSinceTheLastReplyIsSent() {
        let picture = APIImage(data: Data([1, 2, 3]), mimeType: "image/jpeg")
        let messages = [
            APIMessage(role: .user, text: "open Notes", images: [picture]),
            APIMessage(role: .assistant, text: "", toolCalls: [APIToolCall(id: "a", name: "open", arguments: #"{"target": "Notes"}"#)]),
            APIMessage(role: .tool, text: "OK", toolCallID: "a", toolName: "open"),
            APIMessage(role: .tool, text: "No such app", toolCallID: "b", toolName: "menu", isError: true),
            APIMessage(role: .user, text: "The screen now:", images: [picture]),
        ]
        let new = PilotClaudeCodeClient.newSinceLastReply(messages)
        XCTAssertEqual(new.compactMap { $0["text"] as? String }, ["[open] OK", "[menu failed] No such app", "The screen now:"])
        XCTAssertEqual(new.filter { $0["type"] as? String == "image" }.count, 1)

        let whole = PilotClaudeCodeClient.transcript(messages)
        let texts = whole.compactMap { $0["text"] as? String }
        XCTAssertTrue(texts.contains("[Your reply]\n" + #"CALL open {"target": "Notes"}"#))
        XCTAssertTrue(texts.contains("[User] open Notes"))
        XCTAssertEqual(texts.last, "Go on from here.")
        XCTAssertEqual(whole.filter { $0["type"] as? String == "image" }.count, 2)

        // A job's first request is sent as it is.
        XCTAssertEqual(PilotClaudeCodeClient.transcript(Array(messages.prefix(1))).compactMap { $0["text"] as? String }, ["open Notes"])
    }

    @MainActor func testToolGuideListsPilotsToolsAndLeavesOutSwitchedOffActions() {
        let toolset = PilotClaudeBrain.computerToolset(helped: true)
        let off = PilotClaudeCodeClient.offActions([toolset])
        XCTAssertTrue(off.contains("screenshot"))
        XCTAssertTrue(off.contains("zoom"))
        let guide = PilotClaudeCodeClient.systemPrompt(system: "SYSTEM", tools: PilotClaudeBrain.tools(pauses: true, helped: true), toolsets: [toolset])
        XCTAssertTrue(guide.hasPrefix("SYSTEM"))
        XCTAssertTrue(guide.contains("- left_click "))
        XCTAssertFalse(guide.contains("- screenshot "))
        XCTAssertTrue(guide.contains("- click_on: "))
        XCTAssertTrue(guide.contains("- done: "))
        XCTAssertTrue(guide.contains("- confirm: "))
    }

    func testEffortFollowsThinking() {
        XCTAssertEqual(PilotClaudeCodeClient.effort(.off), "low")
        XCTAssertEqual(PilotClaudeCodeClient.effort(nil), "low")
        XCTAssertEqual(PilotClaudeCodeClient.effort(.adaptive(effort: "medium")), "medium")
    }

    func testSettingsKeepTheSignInChoice() throws {
        XCTAssertEqual(PilotSettings().claudeAccess, .apiKey)
        let old = try JSONDecoder().decode(PilotSettings.self, from: Data(#"{"claudeModel":"claude-haiku-5-5"}"#.utf8))
        XCTAssertEqual(old.claudeAccess, .apiKey)
        var settings = PilotSettings()
        settings.claudeAccess = .claudeCode
        let again = try JSONDecoder().decode(PilotSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.claudeAccess, .claudeCode)
    }
}
