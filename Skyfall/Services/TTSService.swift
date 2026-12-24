import Foundation

/// Why a voice provider couldn't speak.
enum TTSError: LocalizedError, Equatable {
    case notConfigured(String)
    case invalidURL
    case http(status: Int, message: String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .notConfigured(let message):
            message
        case .invalidURL:
            "That voice server address isn't valid."
        case .http(let status, let message):
            Self.httpDescription(status: status, message: message)
        case .emptyAudio:
            "The voice provider sent back no audio."
        }
    }

    private static func httpDescription(status: Int, message: String) -> String {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = detail.count > 320 ? String(detail.prefix(320)) + "…" : detail
        let base: String
        switch status {
        case 400, 422: base = "The voice request was turned down (HTTP \(status)). Check the voice, model and settings."
        case 401, 403: base = "The voice provider didn't accept the API key (HTTP \(status))."
        case 402: base = "The voice provider's account is out of credit (HTTP 402)."
        case 404: base = "That voice or model wasn't found (HTTP 404)."
        case 429: base = "The voice provider's limit or quota was reached (HTTP 429)."
        case 500...599: base = "The voice provider had a server error (HTTP \(status))."
        default: base = "The voice request failed (HTTP \(status))."
        }
        return clipped.isEmpty ? base : "\(base) \(clipped)"
    }
}

/// A voice in the user's ElevenLabs library.
struct ElevenLabsVoice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let category: String
    let labels: [String: String]
    let description: String

    var subtitle: String {
        var parts: [String] = []
        if !category.isEmpty { parts.append(category.capitalized) }
        for key in ["gender", "accent", "age", "use_case", "descriptive"] {
            if let value = labels[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                parts.append(value.capitalized)
            }
        }
        if parts.isEmpty, !description.isEmpty {
            return String(description.prefix(80))
        }
        return parts.prefix(3).joined(separator: " · ")
    }
}

/// A text-to-speech model OpenRouter offers, with what it accepts.
struct OpenRouterTTSModel: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let voices: [String]
    let formats: [String]
    let supportsSpeed: Bool
    let speedMin: Double
    let speedMax: Double
    let supportsInstructions: Bool
    let description: String
    /// Set for a realtime model, which is spoken to over a WebSocket instead of `/audio/speech`.
    var realtime: OpenRouterRealtime.Schema? = nil

    var shortName: String {
        if let range = name.range(of: ": ") {
            let stripped = String(name[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty { return stripped }
        }
        return name.isEmpty ? id : name
    }

    var vendorName: String {
        if let colon = name.firstIndex(of: ":") {
            return String(name[..<colon]).trimmingCharacters(in: .whitespaces)
        }
        if let slash = id.firstIndex(of: "/") {
            return String(id[..<slash]).capitalized
        }
        return "OpenRouter"
    }

    var preferredFormat: String {
        if formats.contains("mp3") { return "mp3" }
        if formats.contains("wav") { return "wav" }
        return "pcm"
    }

    var summary: String {
        "\(vendorName) · \(realtime == nil ? "" : "Realtime · ")\(voiceSummary)"
    }

    var voiceSummary: String {
        voices.isEmpty ? "Model default voice" : "\(voices.count) \(voices.count == 1 ? "voice" : "voices")"
    }

    /// Turns provider voice keys like "af_bella", "en_paul_happy" or "en-US-Harper:MAI-Voice-2.1"
    /// into names people can scan and search without seeing raw identifiers.
    static func friendlyVoiceName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Default voice" }

        if let colon = trimmed.firstIndex(of: ":") {
            let prefix = String(trimmed[..<colon])
            let parts = prefix.split(separator: "-").map(String.init)
            if parts.count >= 3, parts[0].count == 2, parts[1].count == 2 {
                let name = parts[2...].joined(separator: " ")
                return "\(titleCased(name)) (\(parts[0].uppercased())-\(parts[1].uppercased()))"
            }
        }

        var value = trimmed
        for prefix in ["aai-", "flux-audio-"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        value = value.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let words = value.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return trimmed }

        // Drop a leading language prefix such as "en" or "gb" from names like "en_paul_neutral".
        var start = 0
        if words.count > 1, words[0].count == 2, words[0].allSatisfy({ $0.isLetter }) {
            start = 1
        }
        let remaining = Array(words.dropFirst(start))
        let titled = remaining.map { word -> String in
            guard let first = word.first else { return word }
            return String(first).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        return titled.isEmpty ? titleCased(trimmed) : titled
    }

    private static func titleCased(_ text: String) -> String {
        text.split(separator: " ").map { word -> String in
            guard let first = word.first else { return String(word) }
            return String(first).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}

/// PCM stream attributes parsed from OpenRouter's `Content-Type: audio/pcm;rate=…;channels=…` header.
struct PCMFormat: Equatable, Sendable {
    var sampleRate: Int = 24_000
    var channels: Int = 1

    static func parse(contentType: String?) -> PCMFormat {
        var format = PCMFormat()
        let parts = (contentType ?? "").split(separator: ";")
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            switch pair[0].lowercased() {
            case "rate":
                if let value = Int(pair[1]) {
                    format.sampleRate = min(max(value, 8_000), 192_000)
                }
            case "channels":
                if let value = Int(pair[1]) {
                    format.channels = min(max(value, 1), 2)
                }
            default:
                break
            }
        }
        return format
    }
}

struct TTSAudioResponse: Sendable {
    let data: Data
    let contentType: String?
}

/// Builds and sends the text-to-speech requests for ElevenLabs and OpenRouter. Each request has its
/// own short-lived URLSession, let go as soon as the audio is in.
enum TTSService {
    static let elevenLabsDefaultModel = "eleven_v4"
    static let openRouterBaseURL = "https://openrouter.ai/api/v1"

    /// The audio for `text`, as the file a player can open (MP3 or WAV).
    static func synthesize(
        text: String,
        settings: SpeechSettings,
        elevenLabsAPIKey: String,
        openRouterAPIKey: String
    ) async throws -> Data {
        switch settings.provider {
        case .system:
            throw TTSError.notConfigured("The Mac's own voice speaks on this Mac and doesn't use a request.")
        case .elevenLabs:
            let request = try makeElevenLabsRequest(text: text, settings: settings, apiKey: elevenLabsAPIKey)
            return try await perform(request).data
        case .openRouter:
            let request = try makeOpenRouterTTSRequest(text: text, settings: settings, apiKey: openRouterAPIKey)
            let response = try await perform(request)
            let format = settings.openRouterTTSFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if format == "pcm" {
                let pcm = PCMFormat.parse(contentType: response.contentType)
                return wrapPCMAsWAV(response.data, sampleRate: pcm.sampleRate, channels: pcm.channels)
            }
            return response.data
        }
    }

    // MARK: - ElevenLabs

    static func makeElevenLabsRequest(text: String, settings: SpeechSettings, apiKey: String) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TTSError.notConfigured("There's no ElevenLabs API key in Settings → Voice.")
        }
        let voiceID = settings.elevenLabsVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voiceID.isEmpty else {
            throw TTSError.notConfigured("No ElevenLabs voice is chosen in Settings → Voice.")
        }
        let encodedVoice = voiceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? voiceID
        var components = URLComponents(string: "https://api.elevenlabs.io/v1/text-to-speech/\(encodedVoice)")
        components?.queryItems = [URLQueryItem(name: "output_format", value: "mp3_44100_128")]
        guard let url = components?.url else {
            throw TTSError.notConfigured("That ElevenLabs voice ID can't be used in a URL.")
        }

        let model = settings.elevenLabsModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = model.isEmpty ? elevenLabsDefaultModel : model
        let stability = min(max(settings.elevenLabsStability, 0), 1)
        let similarity = min(max(settings.elevenLabsSimilarity, 0), 1)
        let style = min(max(settings.elevenLabsStyle, 0), 1)
        let speed = min(max(settings.elevenLabsSpeed, 0.7), 1.2)

        let body: [String: Any] = [
            "text": text,
            "model_id": resolvedModel,
            "voice_settings": [
                "stability": stability,
                "similarity_boost": similarity,
                "style": style,
                "use_speaker_boost": settings.elevenLabsSpeakerBoost,
                "speed": speed
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: - ElevenLabs voice library

    static func makeElevenLabsVoicesRequest(apiKey: String) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TTSError.notConfigured("Save your ElevenLabs API key first, then load voices.")
        }
        guard let url = URL(string: "https://api.elevenlabs.io/v1/voices") else { throw TTSError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func fetchElevenLabsVoices(apiKey: String) async throws -> [ElevenLabsVoice] {
        let request = try makeElevenLabsVoicesRequest(apiKey: apiKey)
        let (data, http) = try await load(request, timeout: 30)
        guard (200..<300).contains(http.statusCode) else {
            throw TTSError.http(status: http.statusCode, message: APIClient.parseErrorMessage(data) ?? "")
        }
        return try parseElevenLabsVoices(data)
    }

    static func parseElevenLabsVoices(_ data: Data) throws -> [ElevenLabsVoice] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawVoices = object["voices"] as? [[String: Any]] else {
            throw TTSError.emptyAudio
        }
        var voices: [ElevenLabsVoice] = []
        for raw in rawVoices {
            guard let id = raw["voice_id"] as? String, !id.isEmpty else { continue }
            let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let labels = raw["labels"] as? [String: String] ?? [:]
            voices.append(
                ElevenLabsVoice(
                    id: id,
                    name: (name?.isEmpty ?? true) ? "Unnamed voice" : (name ?? "Unnamed voice"),
                    category: raw["category"] as? String ?? "",
                    labels: labels,
                    description: raw["description"] as? String ?? ""
                )
            )
        }
        return voices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - OpenRouter text-to-speech

    private static func catalogCacheURL() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("Skyfall", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("openrouter-tts-models.json")
    }

    /// OpenRouter's text-to-speech models. The list is kept for 12 hours, as it's the same for everyone.
    static func fetchOpenRouterTTSModels(apiKey: String, cacheMaxAge: TimeInterval = 12 * 60 * 60) async throws -> [OpenRouterTTSModel] {
        guard let url = URL(string: openRouterBaseURL + "/audio/speech/models") else { throw TTSError.invalidURL }

        let cacheFile = catalogCacheURL()
        if cacheMaxAge > 0, let cacheFile,
           let attributes = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modified = attributes[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < cacheMaxAge,
           let cachedData = try? Data(contentsOf: cacheFile),
           let cached = try? parseOpenRouterTTSModels(cachedData),
           !cached.isEmpty {
            return cached
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Skyfall", forHTTPHeaderField: "X-Title")
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let (data, http) = try await load(request, timeout: 30)
        guard (200..<300).contains(http.statusCode) else {
            throw TTSError.http(status: http.statusCode, message: APIClient.parseErrorMessage(data) ?? "")
        }
        let models = try parseOpenRouterTTSModels(data)
        if let cacheFile {
            try? data.write(to: cacheFile, options: .atomic)
        }
        return models
    }

    static func parseOpenRouterTTSModels(_ data: Data) throws -> [OpenRouterTTSModel] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawModels = object["data"] as? [[String: Any]] else {
            throw TTSError.emptyAudio
        }
        var models: [OpenRouterTTSModel] = []
        for raw in rawModels {
            guard let id = raw["id"] as? String, !id.isEmpty else { continue }
            let name = (raw["name"] as? String) ?? id
            let description = (raw["description"] as? String) ?? ""

            var parameters: [String: Any] = [:]
            if let outputs = raw["output_modalities"] as? [[String: Any]],
               let speech = outputs.first(where: { ($0["type"] as? String) == "speech" }),
               let supported = speech["supported_parameters"] as? [String: Any] {
                parameters = supported
            }
            if parameters.isEmpty, let endpoints = raw["endpoints"] as? [[String: Any]],
               let outputs = endpoints.first?["output_modalities"] as? [[String: Any]],
               let speech = outputs.first(where: { ($0["type"] as? String) == "speech" }),
               let supported = speech["supported_parameters"] as? [String: Any] {
                parameters = supported
            }

            let voices = ((parameters["voice"] as? [String: Any])?["values"] as? [String]) ?? []
            let formats = ((parameters["response_format"] as? [String: Any])?["values"] as? [String]) ?? ["mp3", "pcm"]
            let speed = parameters["speed"] as? [String: Any]
            let speedMin = doubleValue(speed?["min"]) ?? 0.5
            let speedMax = doubleValue(speed?["max"]) ?? 2.0

            models.append(
                OpenRouterTTSModel(
                    id: id,
                    name: name,
                    voices: voices,
                    formats: formats.isEmpty ? ["mp3", "pcm"] : formats,
                    supportsSpeed: speed != nil,
                    speedMin: speedMin,
                    speedMax: speedMax,
                    supportsInstructions: parameters["instructions"] != nil,
                    description: description
                )
            )
        }
        return models
    }

    static func makeOpenRouterTTSRequest(text: String, settings: SpeechSettings, apiKey: String) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TTSError.notConfigured("There's no OpenRouter API key in Settings → Voice.")
        }
        let model = settings.openRouterTTSModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw TTSError.notConfigured("No OpenRouter text-to-speech model is chosen in Settings → Voice.")
        }
        guard let url = URL(string: openRouterBaseURL + "/audio/speech") else { throw TTSError.invalidURL }

        let requestedFormat = settings.openRouterTTSFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let format = ["mp3", "pcm", "wav"].contains(requestedFormat) ? requestedFormat : "mp3"
        var body: [String: Any] = [
            "model": model,
            "input": text,
            "response_format": format
        ]
        let voice = settings.openRouterTTSVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !voice.isEmpty { body["voice"] = voice }
        let instructions = settings.openRouterTTSInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty { body["instructions"] = instructions }
        if abs(settings.openRouterTTSSpeed - 1.0) > 0.0001 {
            body["speed"] = min(max(settings.openRouterTTSSpeed, 0.25), 4.0)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("Skyfall", forHTTPHeaderField: "X-Title")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg, audio/wav, audio/pcm, */*", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Wraps raw signed 16-bit little-endian PCM from OpenRouter into a playable WAV container.
    static func wrapPCMAsWAV(_ pcm: Data, sampleRate: Int = 24_000, channels: Int = 1, bitsPerSample: Int = 16) -> Data {
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = pcm.count
        let riffSize = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + dataSize)
        data.append(contentsOf: Array("RIFF".utf8))
        appendUInt32LE(UInt32(riffSize), to: &data)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendUInt32LE(16, to: &data)
        appendUInt16LE(1, to: &data) // PCM
        appendUInt16LE(UInt16(channels), to: &data)
        appendUInt32LE(UInt32(sampleRate), to: &data)
        appendUInt32LE(UInt32(byteRate), to: &data)
        appendUInt16LE(UInt16(blockAlign), to: &data)
        appendUInt16LE(UInt16(bitsPerSample), to: &data)
        data.append(contentsOf: Array("data".utf8))
        appendUInt32LE(UInt32(dataSize), to: &data)
        data.append(pcm)
        return data
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let string = value as? String { return Double(string) }
        return nil
    }

    // MARK: - Transport & errors

    /// Sends `request` on a session of its own, with no cache, and lets the session go once it's answered.
    static func load(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 1.5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TTSError.emptyAudio }
        return (data, http)
    }

    private static func perform(_ request: URLRequest) async throws -> TTSAudioResponse {
        let (data, http) = try await load(request, timeout: 60)
        guard (200..<300).contains(http.statusCode) else {
            throw TTSError.http(status: http.statusCode, message: APIClient.parseErrorMessage(data) ?? "")
        }
        guard !data.isEmpty else { throw TTSError.emptyAudio }
        return TTSAudioResponse(data: data, contentType: http.value(forHTTPHeaderField: "Content-Type"))
    }

    static func friendlyMessage(for error: Error, provider: SpeechProvider) -> String {
        if let tts = error as? TTSError {
            return tts.errorDescription ?? "The voice couldn't be made."
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "No internet connection, which \(provider.name) needs."
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .timedOut:
                return "Couldn't reach \(provider.name). Check the connection and try again."
            default:
                return urlError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}
