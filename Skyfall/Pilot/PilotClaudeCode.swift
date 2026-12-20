import Foundation

/// How Skyfall reaches Claude.
enum PilotClaudeAccess: String, Codable, CaseIterable, Identifiable, Sendable {
    /// An Anthropic API key saved in Skyfall.
    case apiKey
    /// The Claude Code CLI on this Mac, on the account already signed in with `claude`.
    case claudeCode

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apiKey: "Anthropic API key"
        case .claudeCode: "Claude Code sign-in"
        }
    }

    var detail: String {
        switch self {
        case .apiKey: "Skyfall calls Anthropic's API with your key."
        case .claudeCode: "Runs Claude through the Claude Code app on this Mac, on the account you signed in to with `claude`. No API key needed."
        }
    }
}

/// Talks to Claude through the official Claude Code CLI (`claude`), so it runs on the account the
/// user already signed in to with `claude`. Skyfall never reads or reuses the CLI's credentials; it
/// only runs the command.
///
/// The CLI takes no tools from outside, so Pilot's tools are described in the system prompt and
/// Claude writes each action as a `CALL name {json}` line, which is turned back into a tool call
/// as soon as the line is complete. A request with tools keeps a process open and sends only what's
/// new since Claude's last reply, until Skyfall drops old screenshots: then a new process is told the
/// job so far. One without tools runs once and ends.
final class PilotClaudeCodeClient: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var process: PilotClaudeCodeProcess?
    /// Claude's last reply went on past where it was stopped, and it hasn't been told.
    private var cut = false

    init() {}

    deinit {
        process?.terminate()
    }

    func finish() {
        let process = lock.withLock { () -> PilotClaudeCodeProcess? in
            let value = self.process
            self.process = nil
            return value
        }
        process?.terminate()
    }

    func streamChat(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let acts = !request.tools.isEmpty || !request.anthropicTools.isEmpty
        let system = acts ? Self.systemPrompt(request) : request.systemPrompt
        let effort = Self.effort(request.anthropicThinking)
        return AsyncThrowingStream { continuation in
            let process: PilotClaudeCodeProcess
            let content: [[String: Any]]
            do {
                if acts {
                    (process, content) = try self.session(for: request.messages, model: request.modelID, systemPrompt: system, effort: effort)
                } else {
                    process = try PilotClaudeCodeProcess(model: request.modelID, systemPrompt: system, effort: effort)
                    content = Self.transcript(request.messages)
                }
            } catch {
                continuation.finish(throwing: error)
                return
            }
            let reading = Task {
                var calls = PilotClaudeCodeCalls()
                if acts { calls.known = Self.known(request) }
                var left = false
                do {
                    for try await delta in process.send(content) {
                        for event in calls.read(delta) { continuation.yield(event) }
                        // A step whose result Claude has to see: the reply ends there, and the process stays.
                        if acts, calls.isFinished, !left {
                            left = true
                            process.leaveTurn()
                        }
                    }
                    for event in calls.end() { continuation.yield(event) }
                    if calls.wentOn { self.lock.withLock { self.cut = true } }
                    if !acts { process.terminate() }
                    continuation.finish()
                } catch {
                    if !acts { process.terminate() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { reason in
                reading.cancel()
                // Stopped mid-reply: the process is still writing, so it can't be reused.
                if case .cancelled = reason { process.terminate() }
            }
        }
    }

    /// The steps Claude can take in this request.
    static func known(_ request: ChatRequest) -> Set<String> {
        Set(request.tools.map(\.name) + (request.anthropicTools.isEmpty ? [] : computerActions.map(\.name)))
    }

    static let wasCut = "(Your last reply went on past a step whose result you needed to see, so it was stopped at that step: nothing you wrote after it was done.)"

    /// The job's process and what to send it. A process holds every screenshot it was ever sent and
    /// uploads them all again with each request, so once it holds ones Skyfall has dropped, a new one
    /// starts with the job so far: what Skyfall keeps. Kept for a whole job, one process made each reply
    /// wait 2.1 s more for every megabyte of pictures, 25 s by the 82nd step (20 December 2026).
    private func session(for messages: [APIMessage], model: String, systemPrompt: String, effort: String) throws -> (PilotClaudeCodeProcess, [[String: Any]]) {
        try lock.withLock {
            let kept = messages.reduce(0) { $0 + $1.images.count }
            if let process, process.isRunning, process.model == model, process.systemPrompt == systemPrompt, process.effort == effort {
                guard process.hasAnswered else {
                    process.hold(kept)
                    return (process, Self.transcript(messages))
                }
                let new = Self.newSinceLastReply(messages)
                let more = new.filter { $0["type"] as? String == "image" }.count
                if process.imagesHeld + more <= kept {
                    process.hold(more)
                    let told = process.takeCut() || cut
                    cut = false
                    return (process, (told ? [["type": "text", "text": Self.wasCut]] : []) + new)
                }
            }
            process?.terminate()
            cut = false
            let fresh = try PilotClaudeCodePool.take(model: model, systemPrompt: systemPrompt, effort: effort)
            process = fresh
            fresh.hold(kept)
            return (fresh, Self.transcript(messages))
        }
    }

    static func effort(_ thinking: AnthropicThinking?) -> String {
        switch thinking {
        case .adaptive(let effort)?: effort
        default: "low"
        }
    }

    // MARK: What Claude is told

    static func systemPrompt(_ request: ChatRequest) -> String {
        systemPrompt(system: request.systemPrompt, tools: request.tools, toolsets: request.anthropicTools)
    }

    static func systemPrompt(system: String, tools: [ToolDefinition], toolsets: [String]) -> String {
        system + "\n\n" + toolGuide(tools, computer: !toolsets.isEmpty, off: offActions(toolsets))
    }

    /// The computer actions a toolset entry switches off.
    static func offActions(_ toolsets: [String]) -> Set<String> {
        var off = Set<String>()
        for entry in toolsets {
            guard let json = try? JSONSerialization.jsonObject(with: Data(entry.utf8)) as? [String: Any],
                  let configs = json["configs"] as? [String: Any] else { continue }
            for (name, value) in configs where ((value as? [String: Any])?["enabled"] as? Bool) == false { off.insert(name) }
        }
        return off
    }

    static let computerActions: [(name: String, input: String, what: String)] = [
        ("screenshot", "{}", "See the screen again."),
        ("zoom", #"{"region": [x0, y0, x1, y1]}"#, "A sharp close-up of part of the screen."),
        ("left_click", #"{"coordinate": [x, y], "text": "cmd"}"#, "Click. `text` is optional: keys held while clicking, such as \"shift\" or \"cmd\"."),
        ("double_click", #"{"coordinate": [x, y]}"#, "Double-click."),
        ("triple_click", #"{"coordinate": [x, y]}"#, "Triple-click."),
        ("right_click", #"{"coordinate": [x, y]}"#, "Right-click."),
        ("mouse_move", #"{"coordinate": [x, y]}"#, "Move the pointer, such as to show something that appears on hover."),
        ("left_click_drag", #"{"start_coordinate": [x, y], "coordinate": [x, y]}"#, "Drag from one place to another."),
        ("scroll", #"{"coordinate": [x, y], "scroll_direction": "down", "scroll_amount": 5}"#, "Scroll up, down, left or right where the pointer is put."),
        ("type", #"{"text": "..."}"#, "Type text where the keyboard is."),
        ("key", #"{"text": "cmd+shift+g", "repeat": 1}"#, "Press a key or shortcut, such as \"Return\", \"Escape\", \"Tab\" or \"cmd+a\"."),
        ("wait", #"{"duration": 1}"#, "Wait some seconds for what comes by itself, such as a page loading."),
    ]

    static func toolGuide(_ tools: [ToolDefinition], computer: Bool, off: Set<String>) -> String {
        var lines = [
            "# How you act here",
            "",
            "You can't call tools in the usual way here. Instead, write each action on a line of its own, in exactly this form, with nothing else on the line:",
            "",
            "CALL <name> <input as JSON, all on one line>",
            "",
            "For example:",
            #"CALL left_click {"coordinate": [640, 412]}"#,
            #"CALL type {"text": "hello"}"#,
            #"CALL done {}"#,
            "",
            "Each action runs as soon as its line is complete, in the order you write them, so write the whole chain you can predict in one reply. After your reply you're told what came of each action, by name, and shown the screen. A reply ends at the first step whose result you need to see, such as `look`, `expect` or `done`: nothing after it is done. Write no other text: only CALL lines. Coordinates are in screenshot pixels.",
        ]
        if computer {
            lines += ["", "## The mouse and keyboard", ""]
            for action in computerActions where !off.contains(action.name) {
                lines.append("- \(action.name) \(action.input): \(action.what)")
            }
        }
        if !tools.isEmpty {
            lines += ["", "## Skyfall's own tools", ""]
            for tool in tools {
                lines.append("- \(tool.name): \(tool.description)")
                lines.append("  Input: \(compact(tool.parametersJSON))")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func compact(_ json: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return json }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: What's sent

    /// Everything after Claude's last reply: the results of its actions and what came since.
    static func newSinceLastReply(_ messages: [APIMessage]) -> [[String: Any]] {
        let start = messages.lastIndex(where: { $0.role == .assistant }).map { $0 + 1 } ?? 0
        return blocks(messages[start...], withReplies: false)
    }

    /// The whole conversation, for a process that hasn't seen any of it.
    static func transcript(_ messages: [APIMessage]) -> [[String: Any]] {
        guard messages.contains(where: { $0.role == .assistant }) else { return blocks(messages[...], withReplies: false) }
        var content: [[String: Any]] = [["type": "text", "text": "This job was already under way. What you did so far, and what came of it:"]]
        content += blocks(messages[...], withReplies: true)
        content.append(["type": "text", "text": "Go on from here."])
        return content
    }

    private static func blocks(_ messages: ArraySlice<APIMessage>, withReplies: Bool) -> [[String: Any]] {
        var content: [[String: Any]] = []
        for message in messages {
            var text: String
            switch message.role {
            case .assistant:
                guard withReplies else { continue }
                let calls = message.toolCalls.map { line(for: $0) }
                text = (["[Your reply]"] + [message.text.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty } + calls).joined(separator: "\n")
            case .tool:
                text = "[\(message.toolName ?? "action")\(message.isError ? " failed" : "")] \(message.text)"
            case .user:
                text = withReplies ? "[User] \(message.text)" : message.text
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                content.append(["type": "text", "text": text])
            }
            for image in message.images {
                content.append(["type": "image", "source": ["type": "base64", "media_type": image.mimeType, "data": image.data.base64EncodedString()]])
            }
        }
        if content.isEmpty { content.append(["type": "text", "text": "Go on."]) }
        return content
    }

    static func line(for call: APIToolCall) -> String {
        let arguments = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        return "CALL \(call.name) \(arguments.isEmpty ? "{}" : arguments)"
    }
}

/// Turns Claude's streamed text back into tool calls, line by line, each as soon as it's complete:
/// `CALL name {json}` lines, and `<invoke name="…">` blocks, the form Claude falls back to by itself.
/// Sonnet wrote both in one reply; only the `CALL` lines were taken, so clicks it wrote the other way
/// were dropped without a word, 24 times in one run (20 December 2026).
struct PilotClaudeCodeCalls {
    /// After one of these, Claude has to see what came of it before it can go on, so the reply ends
    /// there: anything after it is guessed. One reply wrote out 150 looks in a row and took 41 s.
    static let lastInAReply: Set<String> = ["look", "screenshot", "zoom", "expect", "done", "hand_over", "take_dictation"]
    /// The most steps taken from one reply.
    static let mostCalls = 12

    private var pending = ""
    /// A call whose JSON went over more than one line.
    private var unfinished: (name: String, json: String, lines: Int)?
    /// An `<invoke>` block that hasn't closed yet.
    private var invoking: String?
    private var count = 0
    /// The steps there are. Others are made up: Claude wrote a step named `x` that failed and kept the
    /// click and look after it from being done, twice, and then a reply with nothing in it (20 December 2026).
    var known: Set<String>?
    /// Made-up steps left out.
    private(set) var leftOut: [String] = []
    /// The reply has gone as far as it can: what follows isn't read.
    private(set) var isFinished = false
    /// The step it ended at.
    private(set) var endedAt: String?
    /// Claude wrote more after that step, none of which was taken.
    private(set) var wentOn = false

    mutating func read(_ delta: String) -> [StreamEvent] {
        pending += delta
        var events: [StreamEvent] = []
        while !isFinished, let newline = pending.firstIndex(of: "\n") {
            let line = String(pending[..<newline])
            pending.removeSubrange(...newline)
            events += take(line, last: false)
        }
        if isFinished, !wentOn, !pending.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { wentOn = true }
        return events
    }

    mutating func end() -> [StreamEvent] {
        var events: [StreamEvent] = []
        if !pending.isEmpty {
            events += take(pending, last: true)
            pending = ""
        }
        if let open = unfinished {
            unfinished = nil
            events += call(open.name, open.json)
        }
        if let block = invoking {
            invoking = nil
            events += calls(writtenIn: block)
        }
        return events
    }

    private mutating func take(_ raw: String, last: Bool) -> [StreamEvent] {
        guard !isFinished else { return [] }
        if var open = unfinished {
            open.json += "\n" + raw
            open.lines += 1
            if Self.isJSON(open.json) || open.lines > 40 {
                unfinished = nil
                return call(open.name, open.json)
            }
            unfinished = open
            return []
        }
        if let block = invoking {
            // A new block before this one closed: this one ends where the next begins.
            if Self.opensInvoke(raw) {
                invoking = nil
                return calls(writtenIn: block) + take(raw, last: last)
            }
            let joined = block + "\n" + raw
            if Self.closesInvoke(raw) {
                invoking = nil
                return calls(writtenIn: joined)
            }
            invoking = joined
            return []
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if Self.isWrapping(trimmed) { return [] }
        if Self.opensInvoke(trimmed) {
            if Self.closesInvoke(trimmed) { return calls(writtenIn: raw) }
            invoking = raw
            return []
        }
        guard let (name, json) = Self.parse(raw) else {
            return trimmed.isEmpty ? [] : [.text(raw + (last ? "" : "\n"))]
        }
        if json.hasPrefix("{"), !Self.isJSON(json), !last {
            unfinished = (name, json, 1)
            return []
        }
        return call(name, json)
    }

    private mutating func calls(writtenIn block: String) -> [StreamEvent] {
        (PilotClaudeBrain.writtenCalls(in: block)?.calls ?? []).flatMap { call($0.name, $0.arguments) }
    }

    private mutating func call(_ name: String, _ json: String) -> [StreamEvent] {
        guard !isFinished else { return [] }
        if let known, !known.contains(name) {
            leftOut.append(name)
            return []
        }
        count += 1
        if Self.lastInAReply.contains(name) || count >= Self.mostCalls {
            isFinished = true
            endedAt = name
        }
        return [.toolCalls([APIToolCall(id: "cc_\(count)_\(UUID().uuidString.prefix(6))", name: name, arguments: json.isEmpty ? "{}" : json)])]
    }

    static func opensInvoke(_ line: String) -> Bool {
        line.range(of: #"<(?:\w+:)?invoke\b"#, options: .regularExpression) != nil
    }

    /// The block's end, or a block that is closed in itself, like `<invoke name="look" />`.
    static func closesInvoke(_ line: String) -> Bool {
        line.range(of: #"</(?:\w+:)?invoke\s*>|<(?:\w+:)?invoke\b[^>]*/>"#, options: .regularExpression) != nil
    }

    /// Lines that aren't words: code fences, and a tag alone such as `<function_calls>`, `<look>` or
    /// `<invoke_placeholder>`, which Claude wrote around its steps.
    static func isWrapping(_ line: String) -> Bool {
        line.range(of: #"^(```[\w-]*|</?[A-Za-z_][\w:.-]*\s*/?>)$"#, options: .regularExpression) != nil
    }

    /// `CALL name {json}`, allowing for a bullet, backticks or a colon around it.
    static func parse(_ raw: String) -> (name: String, json: String)? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        while let first = line.first, "-*`>".contains(first) { line.removeFirst(); line = line.trimmingCharacters(in: .whitespaces) }
        while line.hasSuffix("`") { line.removeLast() }
        guard line.hasPrefix("CALL") else { return nil }
        line = String(line.dropFirst(4))
        if line.hasPrefix(":") { line.removeFirst() }
        guard line.first == " " || line.first == "\t" else { return nil }
        line = line.trimmingCharacters(in: .whitespaces)
        let name = String(line.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
        guard !name.isEmpty else { return nil }
        let json = String(line.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
        return (name, json)
    }

    static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }
}

enum PilotClaudeCodeError: LocalizedError {
    case notInstalled
    case exited(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            "Claude Code isn't installed. Install it from claude.com/claude-code and run `claude` once in Terminal to sign in."
        case .exited(let detail):
            detail.isEmpty ? "Claude Code stopped unexpectedly." : "Claude Code stopped: \(detail)"
        case .failed(let detail):
            detail
        }
    }
}

/// A long-lived `claude -p --input-format stream-json` process.
final class PilotClaudeCodeProcess: @unchecked Sendable {
    let model: String
    let systemPrompt: String
    let effort: String

    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var pendingLine = Data()
    private var stderrTail = ""
    private var exited = false
    private var sent = false
    /// Messages sent whose turn hasn't ended yet. The CLI takes them in order, so what it writes
    /// belongs to the oldest; Skyfall waits on the newest.
    private var openTurns = 0
    /// Skyfall stopped reading the oldest turn: its words are dropped, and if it goes on writing, it's stopped.
    private var oldestLeft = false
    private var interruptSent = false
    private var cut = false
    /// Screenshots this process has been sent, which it holds for as long as it runs.
    private var images = 0
    private(set) var isReady = false

    /// For tests: a stand-in for the CLI.
    nonisolated(unsafe) static var executableOverride: URL?

    static func executableURL() -> URL? {
        if let executableOverride { return executableOverride }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.bun/bin/claude"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    static var isInstalled: Bool { executableURL() != nil }

    /// A quiet, empty working folder so the CLI doesn't pick up a project's CLAUDE.md or settings.
    static var workingFolder: URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Skyfall/Claude Code", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func arguments(model: String, systemPrompt: String, effort: String) -> [String] {
        [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
            "--verbose",
            "--model", model,
            "--effort", effort,
            "--system-prompt", systemPrompt,
            // Pilot acts through its own commands; the CLI gets no tools of its own.
            "--tools", "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence"
        ]
    }

    init(model: String, systemPrompt: String, effort: String) throws {
        guard let executable = Self.executableURL() else { throw PilotClaudeCodeError.notInstalled }
        self.model = model
        self.systemPrompt = systemPrompt
        self.effort = effort
        process.executableURL = executable
        process.arguments = Self.arguments(model: model, systemPrompt: systemPrompt, effort: effort)
        process.currentDirectoryURL = Self.workingFolder
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", environment["PATH"] ?? ""].joined(separator: ":")
        // Never let a stray key in Skyfall's environment override the signed-in account.
        environment.removeValue(forKey: "ANTHROPIC_API_KEY")
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.consume(data)
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.lock.withLock {
                self.stderrTail = String((self.stderrTail + String(decoding: data, as: UTF8.self)).suffix(600))
            }
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            let (continuation, tail) = self.lock.withLock { () -> (AsyncThrowingStream<String, Error>.Continuation?, String) in
                self.exited = true
                let pending = self.continuation
                self.continuation = nil
                return (pending, self.stderrTail)
            }
            continuation?.finish(throwing: PilotClaudeCodeError.exited(Self.friendly(tail, status: process.terminationStatus)))
        }
        try process.run()
    }

    var isRunning: Bool { lock.withLock { !exited } && process.isRunning }

    /// Whether it has been sent anything, so it holds part of a conversation.
    var hasAnswered: Bool { lock.withLock { sent } }

    /// Sends one user message and streams the reply's text until the turn's result arrives.
    func send(_ content: [[String: Any]]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let alreadyExited = lock.withLock { () -> Bool in
                if exited { return true }
                self.continuation?.finish()
                self.continuation = continuation
                sent = true
                openTurns += 1
                // A turn still open from before is one Skyfall has stopped reading.
                if openTurns > 1 { oldestLeft = true }
                return false
            }
            if alreadyExited {
                continuation.finish(throwing: PilotClaudeCodeError.exited(Self.friendly(lock.withLock { stderrTail }, status: process.terminationStatus)))
                return
            }
            let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
            do {
                try write(message)
            } catch {
                lock.withLock { self.continuation = nil }
                continuation.finish(throwing: PilotClaudeCodeError.failed("Couldn't talk to Claude Code: \(error.localizedDescription)"))
                return
            }
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.terminate() }
            }
        }
    }

    /// Skyfall has read all it needs of the reply being written. The process goes on with the job:
    /// the rest of the reply is dropped, and if Claude keeps writing, it's stopped.
    func leaveTurn() {
        let continuation = lock.withLock { () -> AsyncThrowingStream<String, Error>.Continuation? in
            guard openTurns > 0 else { return nil }
            oldestLeft = true
            let value = self.continuation
            self.continuation = nil
            return value
        }
        continuation?.finish()
    }

    /// Whether a reply was stopped since this was last asked, so Claude can be told.
    func takeCut() -> Bool {
        lock.withLock {
            defer { cut = false }
            return cut
        }
    }

    var imagesHeld: Int { lock.withLock { images } }

    func hold(_ more: Int) {
        lock.withLock { images += more }
    }

    private let writing = NSLock()

    private func write(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try writing.withLock { try stdin.fileHandleForWriting.write(contentsOf: data) }
    }

    /// Stops the reply being written; the process stays, with the job so far.
    private func interrupt() {
        try? write(["type": "control_request", "request_id": "skyfall_\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
    }

    func terminate() {
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        let pending = lock.withLock { () -> AsyncThrowingStream<String, Error>.Continuation? in
            exited = true
            let value = continuation
            continuation = nil
            return value
        }
        pending?.finish()
    }

    // MARK: Reading

    private func consume(_ data: Data) {
        guard !data.isEmpty else { return }
        var lines: [Data] = []
        lock.withLock {
            pendingLine.append(data)
            while let newline = pendingLine.firstIndex(of: 0x0A) {
                lines.append(pendingLine[pendingLine.startIndex..<newline])
                pendingLine.removeSubrange(pendingLine.startIndex...newline)
            }
        }
        for line in lines { handle(line) }
    }

    private func handle(_ line: Data) {
        guard let event = Self.parse(line) else { return }
        switch event {
        case .ready:
            lock.withLock { isReady = true }
        case .text(let delta):
            let (continuation, stop) = lock.withLock { () -> (AsyncThrowingStream<String, Error>.Continuation?, Bool) in
                guard oldestLeft else { return (self.continuation, false) }
                // Words of a reply Skyfall has left: Claude is still writing, so it's stopped.
                guard !interruptSent, !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (nil, false) }
                interruptSent = true
                cut = true
                return (nil, true)
            }
            continuation?.yield(delta)
            if stop { interrupt() }
        case .result(let error):
            let continuation = lock.withLock { () -> AsyncThrowingStream<String, Error>.Continuation? in
                openTurns = max(0, openTurns - 1)
                let left = oldestLeft
                oldestLeft = false
                interruptSent = false
                // The end of a reply Skyfall had left, stopped or not, is no news.
                guard !left, openTurns == 0 else { return nil }
                let value = self.continuation
                self.continuation = nil
                return value
            }
            if let error {
                continuation?.finish(throwing: PilotClaudeCodeError.failed(error))
            } else {
                continuation?.finish()
            }
        }
    }

    enum Event: Equatable {
        case ready
        case text(String)
        case result(error: String?)
    }

    static func parse(_ line: Data) -> Event? {
        guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        switch type {
        case "system":
            return (json["subtype"] as? String) == "init" ? .ready : nil
        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  event["type"] as? String == "content_block_delta",
                  let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return nil }
            return .text(text)
        case "result":
            let isError = (json["is_error"] as? Bool) == true || ((json["subtype"] as? String).map { $0 != "success" } ?? false)
            if isError {
                let message = (json["result"] as? String) ?? (json["subtype"] as? String) ?? "Claude Code returned an error."
                return .result(error: friendly(message, status: 1))
            }
            return .result(error: nil)
        default:
            return nil
        }
    }

    static func friendly(_ raw: String, status: Int32) -> String {
        let lower = raw.lowercased()
        if lower.contains("not logged in") || lower.contains("please run /login") || lower.contains("invalid api key") || lower.contains("authentication") {
            return "Claude Code isn't signed in. Run `claude` in Terminal once and sign in, then try again."
        }
        if lower.contains("rate limit") || lower.contains("usage limit") {
            return "Claude Code hit a usage limit. Try again later, or use an API key in Skyfall's Settings."
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "exit status \(status)" : String(trimmed.suffix(300))
    }
}

/// Keeps one warmed-up Claude Code process ready so a new job starts without the CLI's start-up
/// delay. Each job takes the spare and a new one starts in the background.
enum PilotClaudeCodePool {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var spare: PilotClaudeCodeProcess?

    static func prewarm(model: String, systemPrompt: String, effort: String) {
        lock.withLock {
            if let spare, spare.isRunning, spare.model == model, spare.systemPrompt == systemPrompt, spare.effort == effort { return }
            spare?.terminate()
            spare = try? PilotClaudeCodeProcess(model: model, systemPrompt: systemPrompt, effort: effort)
        }
    }

    static func take(model: String, systemPrompt: String, effort: String) throws -> PilotClaudeCodeProcess {
        let kept = lock.withLock { () -> PilotClaudeCodeProcess? in
            defer { spare = nil }
            if let spare, spare.isRunning, spare.model == model, spare.systemPrompt == systemPrompt, spare.effort == effort, !spare.hasAnswered { return spare }
            spare?.terminate()
            return nil
        }
        let process = try kept ?? PilotClaudeCodeProcess(model: model, systemPrompt: systemPrompt, effort: effort)
        Task.detached {
            try? await Task.sleep(for: .seconds(2))
            prewarm(model: model, systemPrompt: systemPrompt, effort: effort)
        }
        return process
    }

    static func drain() {
        lock.withLock {
            spare?.terminate()
            spare = nil
        }
    }
}
