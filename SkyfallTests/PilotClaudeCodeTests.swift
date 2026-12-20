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

    func testStepsWrittenEitherWayAreTakenAsTheyArrive() {
        var calls = PilotClaudeCodeCalls()
        var names: [String] = []
        var words: [String] = []
        func read(_ text: String) {
            for event in calls.read(text) {
                switch event {
                case .toolCalls(let new): names += new.map(\.name)
                case .text(let text): words.append(text)
                default: break
                }
            }
        }
        read("<invoke name=\"remember\">\n<parameter name=\"text\">Notes: take the")
        XCTAssertEqual(names, [], "a step is taken once it's complete")
        read(" second one</parameter>\n</invoke>\nCALL left_click {\"coordinate\": [258, 269]}\n")
        XCTAssertEqual(names, ["remember", "left_click"], "in the order written, as each completes")
        read("```\n<function_calls>\n<invoke name=\"left_click\">\n<parameter name=\"coordinate\">[300, 364]</parameter>\n</invoke>\n")
        XCTAssertEqual(names, ["remember", "left_click", "left_click"])
        read("<invoke name=\"key\"><parameter name=\"text\">Return</parameter></invoke>\n</function_calls>\n```\n")
        XCTAssertEqual(names, ["remember", "left_click", "left_click", "key"])
        XCTAssertEqual(words, [], "none of it is words")
    }

    func testAReplyEndsAtAStepWhoseResultClaudeNeeds() {
        var calls = PilotClaudeCodeCalls()
        var names: [String] = []
        for event in calls.read("CALL left_click {\"coordinate\": [1, 2]}\n<invoke name=\"look\">\n</invoke>\n<invoke name=\"look\">\n") {
            if case .toolCalls(let new) = event { names += new.map(\.name) }
        }
        XCTAssertEqual(names, ["left_click", "look"])
        XCTAssertTrue(calls.isFinished)
        XCTAssertEqual(calls.endedAt, "look")
        XCTAssertTrue(calls.wentOn, "it wrote on past the look")
        XCTAssertEqual(calls.read("</invoke>\nCALL left_click {\"coordinate\": [3, 4]}\n"), [])
        XCTAssertEqual(calls.end(), [])

        var quiet = PilotClaudeCodeCalls()
        _ = quiet.read("CALL expect {\"what\": \"the page\"}\n\n")
        XCTAssertTrue(quiet.isFinished)
        XCTAssertFalse(quiet.wentOn)
    }

    func testMadeUpStepsAndLoneTagsAreLeftOut() {
        var calls = PilotClaudeCodeCalls()
        calls.known = ["left_click", "look"]
        let events = calls.read("<invoke_placeholder>\nCALL x {}\n<look>\n</look>\nCALL left_click {\"coordinate\": [510, 266]}\nCALL look {}\n")
        XCTAssertEqual(events.compactMap { if case .toolCalls(let new) = $0 { return new.first?.name } else { return nil } }, ["left_click", "look"],
                       "a made-up step doesn't stop the click and look after it")
        XCTAssertFalse(events.contains { if case .text = $0 { return true } else { return false } }, "tags alone aren't words")
        XCTAssertEqual(calls.leftOut, ["x"])

        let request = ChatRequest(provider: Provider(id: UUID(), kind: .custom, name: "Stub", baseURL: "http://stub.local/v1", apiFormat: .anthropic, reasoningStyle: .none),
                                  modelID: "m", systemPrompt: "", messages: [], effort: .auto, webSearch: false, apiKey: "", customHeaders: [],
                                  tools: [ToolDefinition(name: "done", description: "", parametersJSON: "{}")], anthropicTools: ["{}"])
        let known = PilotClaudeCodeClient.known(request)
        XCTAssertTrue(known.isSuperset(of: ["done", "left_click", "key", "wait"]))
        XCTAssertFalse(known.contains("x"))
    }

    func testAReplyTakesAtMostTwelveSteps() {
        var calls = PilotClaudeCodeCalls()
        let events = calls.read(String(repeating: "CALL key {\"text\": \"Down\"}\n", count: 20))
        XCTAssertEqual(events.count, PilotClaudeCodeCalls.mostCalls)
        XCTAssertTrue(calls.isFinished)
    }

    /// A stand-in for the CLI: it takes its messages one at a time, as `claude` does, and answers
    /// with what it was sent.
    static let standIn = #"""
    #!/bin/sh
    n=0
    answer() {
      n=$((n+1))
      case "$1" in
        *"already under way"*) ;;
        *"go on and on"*)
          printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"CALL left_click {\"coordinate\": [1, 2]}\nCALL look {}\n"}}}'
          printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"CALL key {\"text\": \"a\"}\n"}}}'
          IFS= read -r next
          printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true}'
          case "$next" in *control_request*) ;; *) answer "$next" ;; esac
          return ;;
      esac
      images=$(printf '%s' "$1" | grep -o '"type":"image"' | wc -l | tr -d ' ')
      told=no
      case "$1" in *"stopped at that step"*) told=yes ;; esac
      printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"CALL done {\\"message\\": \\"%s %s %s %s\\"}\\n"}}}\n' "$$" "$n" "$images" "$told"
      printf '%s\n' '{"type":"result","subtype":"success","is_error":false}'
    }
    while IFS= read -r line; do
      case "$line" in *control_request*) continue ;; esac
      answer "$line"
    done
    """#

    func testAStoppedReplyIsToldAndOldScreenshotsStartANewProcess() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("claude")
        try Self.standIn.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        PilotClaudeCodePool.drain()
        PilotClaudeCodeProcess.executableOverride = script
        defer {
            PilotClaudeCodeProcess.executableOverride = nil
            PilotClaudeCodePool.drain()
            try? FileManager.default.removeItem(at: folder)
        }
        let client = PilotClaudeCodeClient()
        defer { client.finish() }
        let picture = APIImage(data: Data([1, 2, 3]), mimeType: "image/jpeg")
        func ask(_ messages: [APIMessage]) async throws -> [APIToolCall] {
            let provider = Provider(id: UUID(), kind: .custom, name: "Stub", baseURL: "http://stub.local/v1", apiFormat: .anthropic, reasoningStyle: .none)
            let request = ChatRequest(provider: provider, modelID: "claude-sonnet-5-5", systemPrompt: "sys", messages: messages,
                                      effort: .auto, webSearch: false, apiKey: "", customHeaders: [],
                                      tools: [ToolDefinition(name: "look", description: "Look.", parametersJSON: #"{"type": "object"}"#),
                                              ToolDefinition(name: "done", description: "Finish.", parametersJSON: #"{"type": "object"}"#)],
                                      anthropicTools: [#"{"type": "computer_toolset_20260801", "name": "computer"}"#])
            var calls: [APIToolCall] = []
            for try await event in client.streamChat(request) {
                if case .toolCalls(let new) = event { calls += new }
            }
            return calls
        }
        func said(_ calls: [APIToolCall]) throws -> [String] {
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(calls.first).arguments.utf8)) as? [String: Any])
            return (input["message"] as? String ?? "").split(separator: " ").map(String.init)
        }

        var messages = [APIMessage(role: .user, text: "go on and on", images: [picture])]
        let first = try await ask(messages)
        XCTAssertEqual(first.map(\.name), ["left_click", "look"], "the reply ends at the look")

        messages.append(APIMessage(role: .assistant, text: "", toolCalls: first))
        messages.append(APIMessage(role: .tool, text: "OK", toolCallID: first[0].id, toolName: "left_click"))
        messages.append(APIMessage(role: .tool, text: "", images: [picture], toolCallID: first[1].id, toolName: "look"))
        let second = try said(try await ask(messages))
        XCTAssertEqual(second.dropFirst().map { $0 }, ["2", "1", "yes"], "the same process, sent only the new screenshot, and told the reply was stopped")

        // Skyfall drops the first screenshot: the process still holds it, so a new one takes over.
        messages.append(APIMessage(role: .assistant, text: "", toolCalls: [APIToolCall(id: "d", name: "done", arguments: "{}")]))
        messages.append(APIMessage(role: .tool, text: "Not finished.", toolCallID: "d", toolName: "done", isError: true))
        messages.append(APIMessage(role: .user, text: "The screen now:", images: [picture]))
        messages[0].images = []
        let third = try said(try await ask(messages))
        XCTAssertNotEqual(third.first, second.first, "a new process")
        XCTAssertEqual(third.dropFirst().map { $0 }, ["1", "2", "no"], "told the job so far, with only the screenshots Skyfall kept")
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
