import Foundation

// MARK: - Wire types

struct APIImage: Sendable, Equatable {
    var data: Data
    var mimeType: String
}

struct APIToolCall: Equatable, Sendable {
    var id: String
    var name: String
    var arguments: String
    /// Set when the call is a member of an Anthropic toolset ("computer"). It has to be sent back
    /// with the call and with its result.
    var toolset: String? = nil
}

struct APIMessage: Sendable, Equatable {
    var role: ChatRole
    var text: String
    var images: [APIImage] = []
    var toolCalls: [APIToolCall] = []
    var toolCallID: String? = nil
    var toolName: String? = nil
    /// For tool results: the toolset the call belonged to, and whether it failed.
    var toolset: String? = nil
    var isError: Bool = false
    /// Marks the end of a reusable prefix for prompt caching (Anthropic, and OpenRouter models
    /// that support it). Everything up to and including this message can be served from cache.
    var cacheBreakpoint: Bool = false

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && images.isEmpty
            && toolCalls.isEmpty
            && toolCallID == nil
    }
}

struct ChatRequest: Sendable {
    var provider: Provider
    var modelID: String
    var systemPrompt: String
    var messages: [APIMessage]
    var effort: ReasoningEffort
    var webSearch: Bool
    var apiKey: String
    var customHeaders: [HeaderField]
    var stream: Bool = true
    var tools: [ToolDefinition] = []
    /// Tools Anthropic defines itself (such as the computer toolset), as ready-made JSON entries.
    var anthropicTools: [String] = []
    /// Cache the system prompt (Anthropic `cache_control`), for requests that repeat it.
    var cacheSystemPrompt: Bool = false
    /// Thinking control for Anthropic's own API (Pilot). Nil leaves the model's default.
    var anthropicThinking: AnthropicThinking? = nil
}

enum AnthropicThinking: Equatable, Sendable {
    /// As little thinking as the model allows.
    case off
    /// Adaptive thinking at this effort ("low", "medium", "high").
    case adaptive(effort: String)

    /// The request fields for `model`, following each current model's rules: Sonnet 5.5 turns
    /// thinking off with `between_tools`, Sonnet 5.6, Opus 5.5 and 5.6 and Fable can't turn it off
    /// (lowest effort instead), and Haiku 5.5 and older accept `disabled`.
    func fields(for model: String) -> [String: Any] {
        let id = model.lowercased()
        let adaptiveCapable = id.contains("-5") || id.contains("4-6") || id.contains("4-7") || id.contains("4-8")
        switch self {
        case .off:
            if id.contains("sonnet-5-5") { return ["thinking": ["type": "between_tools"]] }
            if id.contains("sonnet-5-6") || id.contains("opus-5-5") || id.contains("opus-5-6") || id.contains("fable") || id.contains("mythos") {
                return ["output_config": ["effort": "low"]]
            }
            return ["thinking": ["type": "disabled"]]
        case .adaptive(let effort):
            guard adaptiveCapable else { return [:] }
            return ["thinking": ["type": "adaptive"], "output_config": ["effort": effort]]
        }
    }
}

enum StreamEvent: Equatable, Sendable {
    case text(String)
    case reasoning(String)
    case usage(TokenUsage)
    case toolCalls([APIToolCall])
    /// Why the model stopped, when it wasn't simply finished ("refusal", "max_tokens").
    case stopped(String)
}

enum APIError: LocalizedError, Equatable {
    case invalidURL(String)
    case invalidRequest(String)
    case missingAPIKey(String)
    case http(status: Int, message: String)
    case stream(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "That endpoint isn't a valid URL. Check the base URL in Settings → Providers."
        case .invalidRequest(let message):
            message
        case .missingAPIKey(let provider):
            "Add your \(provider) API key in Settings → Providers to start chatting."
        case .http(let status, let message):
            Self.httpDescription(status: status, message: message)
        case .stream(let message):
            message
        case .decoding(let message):
            "The provider returned a response Skyfall couldn't read. \(message)"
        }
    }

    private static func httpDescription(status: Int, message: String) -> String {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = detail.count > 360 ? String(detail.prefix(360)) + "…" : detail
        let base: String
        switch status {
        case 400: base = "The provider rejected the request (HTTP 400)."
        case 401, 403: base = "Authentication failed (HTTP \(status)). Check your API key in Settings → Providers."
        case 402: base = "Payment required (HTTP 402). Your provider account may be out of credits."
        case 404: base = "Endpoint or model not found (HTTP 404). Check the base URL and model ID."
        case 408: base = "The provider timed out (HTTP 408). Try again."
        case 413: base = "The request is too large for this model (HTTP 413). Remove an attachment or shorten the chat."
        case 429: base = "Rate limited by the provider (HTTP 429). Wait a moment and try again."
        case 500...599: base = "The provider had a server error (HTTP \(status)). Try again shortly."
        default: base = "The request failed (HTTP \(status))."
        }
        return clipped.isEmpty ? base : "\(base) \(clipped)"
    }
}

// MARK: - Request builder

enum RequestBuilder {
    static func makeURLRequest(for request: ChatRequest) throws -> URLRequest {
        let modelID = request.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { throw APIError.invalidRequest("Choose a model before sending.") }
        guard let url = request.provider.endpointURL(request.provider.apiFormat.endpointName) else {
            throw APIError.invalidURL(request.provider.baseURL)
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 120
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(request.stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if request.provider.kind == .openRouter {
            urlRequest.setValue("Skyfall", forHTTPHeaderField: "X-Title")
        }

        switch request.provider.apiFormat {
        case .openAI:
            if !request.apiKey.isEmpty {
                urlRequest.setValue("Bearer \(request.apiKey)", forHTTPHeaderField: "Authorization")
            }
        case .anthropic:
            if !request.apiKey.isEmpty {
                urlRequest.setValue(request.apiKey, forHTTPHeaderField: "x-api-key")
            }
            urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }

        for header in request.customHeaders where header.enabled {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            urlRequest.setValue(header.value, forHTTPHeaderField: name)
        }

        let body = try makeBody(for: request, modelID: modelID)
        // Sorted keys: Swift dictionaries come out in a different order on every request, and a
        // tool call's arguments re-ordered between requests break the provider's prompt cache.
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    static func makeBody(for request: ChatRequest, modelID: String? = nil) throws -> [String: Any] {
        let resolvedModel = modelID ?? request.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        switch request.provider.apiFormat {
        case .openAI:
            return makeOpenAIBody(request, modelID: resolvedModel)
        case .anthropic:
            return makeAnthropicBody(request, modelID: resolvedModel)
        }
    }

    private static func makeOpenAIBody(_ request: ChatRequest, modelID: String) -> [String: Any] {
        var messages: [[String: Any]] = []
        // OpenRouter passes `cache_control` through to models that support prompt caching.
        let canCache = request.provider.kind == .openRouter
        let system = request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty {
            if canCache && request.cacheSystemPrompt {
                messages.append(["role": "system", "content": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]]])
            } else {
                messages.append(["role": "system", "content": system])
            }
        }

        for message in request.messages where !message.isEmpty {
            if let toolCallID = message.toolCallID {
                messages.append([
                    "role": "tool",
                    "tool_call_id": toolCallID,
                    "content": message.text
                ])
                continue
            }
            var wire: [String: Any] = ["role": message.role.rawValue]
            if message.images.isEmpty {
                wire["content"] = message.text
            } else {
                var parts: [[String: Any]] = []
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(["type": "text", "text": message.text])
                }
                for image in message.images {
                    let dataURL = "data:\(image.mimeType);base64,\(image.data.base64EncodedString())"
                    parts.append(["type": "image_url", "image_url": ["url": dataURL]])
                }
                wire["content"] = parts
            }
            if canCache, message.cacheBreakpoint {
                var parts = (wire["content"] as? [[String: Any]]) ?? [["type": "text", "text": message.text]]
                if let index = parts.lastIndex(where: { ($0["type"] as? String) == "text" }) {
                    parts[index]["cache_control"] = ["type": "ephemeral"]
                }
                wire["content"] = parts
            }
            if !message.toolCalls.isEmpty {
                wire["tool_calls"] = message.toolCalls.map { call -> [String: Any] in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": ["name": call.name, "arguments": call.arguments]
                    ]
                }
            }
            messages.append(wire)
        }

        var body: [String: Any] = [
            "model": modelID,
            "messages": messages,
            "stream": request.stream
        ]
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": schemaObject(tool.parametersJSON)
                    ]
                ]
            }
        }

        switch request.provider.reasoningStyle {
        case .openRouter:
            if let effort = request.effort.apiValue {
                body["reasoning"] = ["effort": effort]
            }
        case .openAI:
            if let effort = request.effort.apiValue {
                body["reasoning_effort"] = effort
            }
        case .none:
            break
        }

        if request.webSearch && request.provider.kind == .openRouter {
            body["plugins"] = [["id": "web"]]
        }
        return body
    }

    private static func makeAnthropicBody(_ request: ChatRequest, modelID: String) -> [String: Any] {
        var messages: [[String: Any]] = []
        for message in request.messages where !message.isEmpty {
            var blocks: [[String: Any]] = []
            let role: String
            if let toolCallID = message.toolCallID {
                role = "user"
                var result: [String: Any] = ["type": "tool_result", "tool_use_id": toolCallID]
                if message.images.isEmpty {
                    result["content"] = message.text
                } else {
                    let text: [[String: Any]] = message.text.isEmpty ? [] : [["type": "text", "text": message.text]]
                    result["content"] = text + message.images.map(imageBlock)
                }
                if let toolset = message.toolset { result["toolset_name"] = toolset }
                if message.isError { result["is_error"] = true }
                blocks.append(result)
            } else {
                role = message.role == .tool ? "user" : message.role.rawValue
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(["type": "text", "text": message.text])
                }
                blocks.append(contentsOf: message.images.map(imageBlock))
                for call in message.toolCalls {
                    var block: [String: Any] = [
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": schemaObject(call.arguments)
                    ]
                    if let toolset = call.toolset { block["toolset_name"] = toolset }
                    blocks.append(block)
                }
            }
            guard !blocks.isEmpty else { continue }
            if message.cacheBreakpoint {
                blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
            }

            // Anthropic expects alternating turns; merge consecutive same-role messages.
            if let last = messages.last, (last["role"] as? String) == role,
               var existing = last["content"] as? [[String: Any]] {
                existing.append(contentsOf: blocks)
                messages[messages.count - 1]["content"] = existing
            } else {
                messages.append(["role": role, "content": blocks])
            }
        }

        var body: [String: Any] = [
            "model": modelID,
            // Sonnet and Opus 5.6 always think a little, and that counts towards it.
            "max_tokens": modelID.contains("-5-6") ? 24_000 : 8192,
            "messages": messages,
            "stream": request.stream
        ]
        if !request.tools.isEmpty || !request.anthropicTools.isEmpty {
            body["tools"] = request.anthropicTools.map(schemaObject) + request.tools.map { tool -> [String: Any] in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": schemaObject(tool.parametersJSON)
                ]
            }
        }
        let system = request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty {
            if request.cacheSystemPrompt {
                body["system"] = [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]]
            } else {
                body["system"] = system
            }
        }
        if let thinking = request.anthropicThinking {
            for (key, value) in thinking.fields(for: modelID) { body[key] = value }
        }
        return body
    }

    private static func imageBlock(_ image: APIImage) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": image.mimeType, "data": image.data.base64EncodedString()]]
    }

    private static func schemaObject(_ json: String) -> [String: Any] {
        if let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        return ["type": "object", "properties": [String: Any]()]
    }
}

// MARK: - SSE parsing

enum SSEEvent: Equatable, Sendable {
    case data(String)
    case done
}

/// Parses individual `data:` lines from OpenAI and Anthropic event streams.
/// Both APIs put a complete, self-describing JSON object on every data line.
struct SSELineParser: Sendable {
    mutating func consume(_ rawLine: String) -> SSEEvent? {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        if line.isEmpty || line.hasPrefix(":") { return nil }
        guard line.hasPrefix("data:") else { return nil }
        var payload = String(line.dropFirst(5))
        if payload.hasPrefix(" ") { payload.removeFirst() }
        payload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty { return nil }
        if payload == "[DONE]" { return .done }
        return .data(payload)
    }
}

// MARK: - Client

/// Accumulates streamed tool-call deltas from OpenAI and Anthropic into complete calls.
struct ToolCallAccumulator: Sendable {
    private var calls: [Int: APIToolCall] = [:]

    mutating func mergeOpenAI(_ raw: [String: Any], defaultIndex: Int) {
        let index = raw["index"] as? Int ?? defaultIndex
        var call = calls[index] ?? APIToolCall(id: "call_\(index)", name: "", arguments: "")
        if let id = raw["id"] as? String, !id.isEmpty { call.id = id }
        let function = raw["function"] as? [String: Any] ?? [:]
        if let name = function["name"] as? String, !name.isEmpty { call.name += name }
        if let arguments = function["arguments"] as? String { call.arguments += arguments }
        calls[index] = call
    }

    mutating func startAnthropic(index: Int, block: [String: Any]) {
        let id = block["id"] as? String ?? "call_\(index)"
        let name = block["name"] as? String ?? ""
        var arguments = ""
        if let input = block["input"] as? [String: Any], !input.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: input),
           let text = String(data: data, encoding: .utf8) {
            arguments = text
        }
        calls[index] = APIToolCall(id: id, name: name, arguments: arguments, toolset: block["toolset_name"] as? String)
    }

    mutating func appendAnthropicArguments(index: Int, partial: String) {
        var call = calls[index] ?? APIToolCall(id: "call_\(index)", name: "", arguments: "")
        call.arguments += partial
        calls[index] = call
    }

    var completed: [APIToolCall] {
        calls.keys.sorted().compactMap { key in
            guard let call = calls[key], !call.name.isEmpty else { return nil }
            return APIToolCall(
                id: call.id,
                name: call.name,
                arguments: call.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : call.arguments,
                toolset: call.toolset
            )
        }
    }

    /// Emits one finished call as soon as the stream moves past it, so callers can act on tool
    /// calls while the model is still writing the rest.
    mutating func flushCall(at index: Int, to continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation) {
        guard let call = calls[index], !call.name.isEmpty else { return }
        calls[index] = nil
        let arguments = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : call.arguments
        continuation.yield(.toolCalls([APIToolCall(id: call.id, name: call.name, arguments: arguments, toolset: call.toolset)]))
    }

    /// OpenAI-style streams finish a call implicitly when the next index starts.
    mutating func flushCalls(before index: Int, to continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation) {
        for earlier in calls.keys.sorted() where earlier < index {
            flushCall(at: earlier, to: continuation)
        }
    }

    mutating func flush(to continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation) {
        let calls = completed
        guard !calls.isEmpty else { return }
        self.calls.removeAll()
        continuation.yield(.toolCalls(calls))
    }
}

/// Mutable holder that lets the streaming task release the request payload once it's encoded.
private final class ChatRequestHolder: @unchecked Sendable {
    var request: ChatRequest?

    init(_ request: ChatRequest) {
        self.request = request
    }
}

/// Anything that answers a chat request with streamed events: Anthropic's API, or Claude Code.
protocol ChatStreaming: Sendable {
    func streamChat(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error>
}

struct APIClient: ChatStreaming {
    let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 900
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    func streamChat(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            // Drop the request (and its encoded image payloads) right after the body is built so it
            // doesn't stay resident for the whole streamed response.
            let holder = ChatRequestHolder(request)
            let task = Task {
                do {
                    let prepared = try autoreleasepool { () -> (URLRequest, APIFormat) in
                        guard let request = holder.request else { throw CancellationError() }
                        let urlRequest = try RequestBuilder.makeURLRequest(for: request)
                        let format = request.provider.apiFormat
                        holder.request = nil
                        return (urlRequest, format)
                    }
                    try await performStream(urlRequest: prepared.0, format: prepared.1, continuation: continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func performStream(
        urlRequest: URLRequest,
        format: APIFormat,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws {
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.decoding("The server returned an unexpected response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try await Self.collect(bytes, limit: 64_000)
            throw Self.errorFromHTTP(status: http.statusCode, data: body)
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/event-stream") {
            try await consumeEventStream(
                bytes,
                format: format,
                continuation: continuation
            )
        } else {
            // Some servers ignore `stream: true` and return one JSON document.
            let data = try await Self.collect(bytes, limit: 32_000_000)
            try Self.consumeCompleteResponse(data, format: format, continuation: continuation)
        }
    }

    private func consumeEventStream(
        _ bytes: URLSession.AsyncBytes,
        format: APIFormat,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws {
        var parser = SSELineParser()
        var inputTokens = 0
        var outputTokens = 0
        var toolAccumulator = ToolCallAccumulator()

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let sse = parser.consume(line) else { continue }
            switch sse {
            case .done:
                toolAccumulator.flush(to: continuation)
                return
            case .data(let payload):
                if try Self.handleEventPayload(
                    payload,
                    format: format,
                    continuation: continuation,
                    inputTokens: &inputTokens,
                    outputTokens: &outputTokens,
                    toolAccumulator: &toolAccumulator
                ) {
                    toolAccumulator.flush(to: continuation)
                    return
                }
            }
        }
        toolAccumulator.flush(to: continuation)
    }

    // MARK: Payload handling

    /// Returns true when the stream signalled completion.
    static func handleEventPayload(
        _ payload: String,
        format: APIFormat,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation,
        inputTokens: inout Int,
        outputTokens: inout Int
    ) throws -> Bool {
        var accumulator = ToolCallAccumulator()
        let finished = try handleEventPayload(
            payload,
            format: format,
            continuation: continuation,
            inputTokens: &inputTokens,
            outputTokens: &outputTokens,
            toolAccumulator: &accumulator
        )
        if finished {
            accumulator.flush(to: continuation)
        }
        return finished
    }

    static func handleEventPayload(
        _ payload: String,
        format: APIFormat,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation,
        inputTokens: inout Int,
        outputTokens: inout Int,
        toolAccumulator: inout ToolCallAccumulator
    ) throws -> Bool {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.stream("The provider sent a malformed streaming update.")
        }

        switch format {
        case .openAI:
            return try handleOpenAIEvent(object, continuation: continuation, toolAccumulator: &toolAccumulator)
        case .anthropic:
            return try handleAnthropicEvent(
                object,
                continuation: continuation,
                inputTokens: &inputTokens,
                outputTokens: &outputTokens,
                toolAccumulator: &toolAccumulator
            )
        }
    }

    private static func handleOpenAIEvent(
        _ object: [String: Any],
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation,
        toolAccumulator: inout ToolCallAccumulator
    ) throws -> Bool {
        if let error = object["error"] {
            throw APIError.stream(Self.message(fromErrorValue: error) ?? "The provider reported an error mid-stream.")
        }
        if let usage = object["usage"] as? [String: Any], let parsed = parseUsage(usage) {
            continuation.yield(.usage(parsed))
        }
        guard let choices = object["choices"] as? [[String: Any]] else { return false }
        for choice in choices {
            let delta = choice["delta"] as? [String: Any] ?? choice["message"] as? [String: Any] ?? [:]
            if let text = extractText(delta["content"]), !text.isEmpty {
                continuation.yield(.text(text))
            }
            if let reasoning = extractReasoning(from: delta), !reasoning.isEmpty {
                continuation.yield(.reasoning(reasoning))
            }
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for (offset, rawCall) in toolCalls.enumerated() {
                    toolAccumulator.flushCalls(before: rawCall["index"] as? Int ?? offset, to: continuation)
                    toolAccumulator.mergeOpenAI(rawCall, defaultIndex: offset)
                }
            }
        }
        return false
    }

    private static func handleAnthropicEvent(
        _ object: [String: Any],
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation,
        inputTokens: inout Int,
        outputTokens: inout Int,
        toolAccumulator: inout ToolCallAccumulator
    ) throws -> Bool {
        let type = object["type"] as? String ?? ""
        switch type {
        case "message_start":
            if let message = object["message"] as? [String: Any],
               let usage = message["usage"] as? [String: Any],
               let input = usage["input_tokens"] as? Int {
                inputTokens = input
                // Only reported when prompt caching is in use.
                let cached = (usage["cache_read_input_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                let written = (usage["cache_creation_input_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
                if cached != nil || written != nil {
                    continuation.yield(.usage(TokenUsage(inputTokens: input, outputTokens: 0, cachedTokens: cached, cacheWriteTokens: written)))
                }
            }
            return false
        case "content_block_start":
            if let block = object["content_block"] as? [String: Any] {
                let blockType = block["type"] as? String
                let index = object["index"] as? Int ?? 0
                if blockType == "text", let text = block["text"] as? String, !text.isEmpty {
                    continuation.yield(.text(text))
                } else if blockType == "thinking", let thinking = block["thinking"] as? String, !thinking.isEmpty {
                    continuation.yield(.reasoning(thinking))
                } else if blockType == "tool_use" {
                    toolAccumulator.startAnthropic(index: index, block: block)
                }
            }
            return false
        case "content_block_delta":
            guard let delta = object["delta"] as? [String: Any] else { return false }
            let deltaType = delta["type"] as? String
            let index = object["index"] as? Int ?? 0
            if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                continuation.yield(.text(text))
            } else if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                continuation.yield(.reasoning(thinking))
            } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String, !partial.isEmpty {
                toolAccumulator.appendAnthropicArguments(index: index, partial: partial)
            }
            return false
        case "content_block_stop":
            if let index = object["index"] as? Int {
                toolAccumulator.flushCall(at: index, to: continuation)
            }
            return false
        case "message_delta":
            if let reason = (object["delta"] as? [String: Any])?["stop_reason"] as? String, ["refusal", "max_tokens"].contains(reason) {
                continuation.yield(.stopped(reason))
            }
            if let usage = object["usage"] as? [String: Any], let output = usage["output_tokens"] as? Int {
                outputTokens = output
            }
            if inputTokens > 0 || outputTokens > 0 {
                continuation.yield(.usage(TokenUsage(inputTokens: inputTokens, outputTokens: outputTokens)))
            }
            return false
        case "message_stop":
            return true
        case "error":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            throw APIError.stream(message ?? "The provider reported an error mid-stream.")
        default:
            return false
        }
    }

    static func consumeCompleteResponse(
        _ data: Data,
        format: APIFormat,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.decoding("The response wasn't valid JSON.")
        }
        if let error = object["error"] {
            throw APIError.stream(Self.message(fromErrorValue: error) ?? "The provider rejected the request.")
        }

        switch format {
        case .openAI:
            if let usage = object["usage"] as? [String: Any], let parsed = parseUsage(usage) {
                continuation.yield(.usage(parsed))
            }
            guard let choices = object["choices"] as? [[String: Any]], let first = choices.first else {
                throw APIError.decoding("No choices were present in the response.")
            }
            let message = first["message"] as? [String: Any] ?? [:]
            if let text = extractText(message["content"]), !text.isEmpty {
                continuation.yield(.text(text))
            }
            if let reasoning = extractReasoning(from: message), !reasoning.isEmpty {
                continuation.yield(.reasoning(reasoning))
            }
            if let rawCalls = message["tool_calls"] as? [[String: Any]] {
                let calls: [APIToolCall] = rawCalls.enumerated().compactMap { index, raw in
                    guard let function = raw["function"] as? [String: Any],
                          let name = function["name"] as? String, !name.isEmpty else { return nil }
                    let id = (raw["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(index)"
                    let arguments: String
                    if let string = function["arguments"] as? String {
                        arguments = string
                    } else if let dict = function["arguments"] as? [String: Any],
                              let data = try? JSONSerialization.data(withJSONObject: dict),
                              let text = String(data: data, encoding: .utf8) {
                        arguments = text
                    } else {
                        arguments = "{}"
                    }
                    return APIToolCall(id: id, name: name, arguments: arguments)
                }
                if !calls.isEmpty { continuation.yield(.toolCalls(calls)) }
            }
        case .anthropic:
            guard let content = object["content"] as? [[String: Any]] else {
                throw APIError.decoding("No content blocks were present in the response.")
            }
            var toolCalls: [APIToolCall] = []
            for block in content {
                let type = block["type"] as? String
                if type == "text", let text = block["text"] as? String, !text.isEmpty {
                    continuation.yield(.text(text))
                } else if type == "thinking", let thinking = block["thinking"] as? String, !thinking.isEmpty {
                    continuation.yield(.reasoning(thinking))
                } else if type == "tool_use" {
                    let index = toolCalls.count
                    let id = block["id"] as? String ?? "call_\(index)"
                    let name = block["name"] as? String ?? ""
                    let arguments: String
                    if let input = block["input"] as? [String: Any],
                       let data = try? JSONSerialization.data(withJSONObject: input),
                       let text = String(data: data, encoding: .utf8) {
                        arguments = text
                    } else {
                        arguments = "{}"
                    }
                    if !name.isEmpty {
                        toolCalls.append(APIToolCall(id: id, name: name, arguments: arguments))
                    }
                }
            }
            if !toolCalls.isEmpty { continuation.yield(.toolCalls(toolCalls)) }
            if let usage = object["usage"] as? [String: Any] {
                let input = usage["input_tokens"] as? Int ?? 0
                let output = usage["output_tokens"] as? Int ?? 0
                if input > 0 || output > 0 {
                    continuation.yield(.usage(TokenUsage(inputTokens: input, outputTokens: output)))
                }
            }
        }
    }

    // MARK: Field extraction

    static func extractText(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let parts = value as? [[String: Any]] {
            var result = ""
            for part in parts {
                if let text = part["text"] as? String {
                    result += text
                } else if let text = part["content"] as? String {
                    result += text
                }
            }
            return result.isEmpty ? nil : result
        }
        if let part = value as? [String: Any], let text = part["text"] as? String { return text }
        return nil
    }

    static func extractReasoning(from container: [String: Any]) -> String? {
        if let reasoning = container["reasoning"] as? String, !reasoning.isEmpty { return reasoning }
        if let reasoning = container["reasoning_content"] as? String, !reasoning.isEmpty { return reasoning }
        if let thinking = container["thinking"] as? String, !thinking.isEmpty { return thinking }
        if let details = container["reasoning_details"] as? [[String: Any]] {
            var result = ""
            for detail in details {
                if let text = detail["text"] as? String {
                    result += text
                } else if let summary = detail["summary"] as? String {
                    result += summary
                }
            }
            if !result.isEmpty { return result }
        }
        return nil
    }

    static func parseUsage(_ usage: [String: Any]) -> TokenUsage? {
        let input = usage["prompt_tokens"] as? Int ?? usage["input_tokens"] as? Int ?? 0
        let output = usage["completion_tokens"] as? Int ?? usage["output_tokens"] as? Int ?? 0
        guard input > 0 || output > 0 else { return nil }
        let cached = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            ?? usage["cache_read_input_tokens"] as? Int
        return TokenUsage(inputTokens: input, outputTokens: output, cachedTokens: cached.flatMap { $0 > 0 ? $0 : nil })
    }

    // MARK: Errors & transport helpers

    static func collect(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var data = Data()
        data.reserveCapacity(min(limit, 4_096))
        for try await byte in bytes {
            data.append(byte)
            if data.count >= limit { break }
        }
        return data
    }

    static func errorFromHTTP(status: Int, data: Data) -> APIError {
        let parsed = parseErrorMessage(data)
        return .http(status: status, message: parsed ?? "")
    }

    static func parseErrorMessage(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] {
                if let message = message(fromErrorValue: error) { return message }
            }
            if let message = object["message"] as? String, !message.isEmpty { return message }
            if let detail = object["detail"] as? String, !detail.isEmpty { return detail }
            if let detail = object["detail"] as? [[String: Any]] {
                let joined = detail.compactMap { $0["msg"] as? String }.joined(separator: ", ")
                if !joined.isEmpty { return joined }
            }
        }
        if let text = String(data: data, encoding: .utf8) {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("<") { return nil }
            return cleaned.isEmpty ? nil : String(cleaned.prefix(600))
        }
        return nil
    }

    static func message(fromErrorValue error: Any) -> String? {
        if let string = error as? String { return string.isEmpty ? nil : string }
        if let dict = error as? [String: Any] {
            if let message = dict["message"] as? String, !message.isEmpty { return message }
            if let metadata = dict["metadata"] as? [String: Any], let raw = metadata["raw"] as? String, !raw.isEmpty {
                return String(raw.prefix(600))
            }
            if let code = dict["code"] as? String, !code.isEmpty { return code }
        }
        return nil
    }

    /// Converts transport failures into messages a person can act on.
    static func friendlyMessage(for error: Error, provider: Provider) -> String {
        if let apiError = error as? APIError {
            return apiError.errorDescription ?? "Something went wrong."
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "No internet connection. Check your network and try again."
            case .timedOut:
                return provider.kind == .local
                    ? "\(provider.name) didn't respond in time. Make sure the server at \(provider.displayBaseURL) is running."
                    : "\(provider.name) timed out. Try again or check the endpoint."
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost:
                return provider.kind == .local
                    ? "Can't reach \(provider.name) at \(provider.displayBaseURL). Make sure Ollama, LM Studio, or your local server is running."
                    : "Can't reach \(provider.name) at \(provider.displayBaseURL). Check the base URL and your connection."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return "Couldn't establish a secure connection to \(provider.name). Check the endpoint's TLS certificate."
            case .badURL, .unsupportedURL:
                return "That endpoint isn't a valid URL. Check the base URL in Settings → Providers."
            case .cancelled:
                return "The request was cancelled."
            default:
                return "Network error: \(urlError.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}
