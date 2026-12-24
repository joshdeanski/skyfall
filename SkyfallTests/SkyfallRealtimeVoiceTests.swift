import XCTest
@testable import Skyfall

/// Replies read out by OpenRouter's realtime models: which ones are offered, what's sent and what's read back.
final class SkyfallRealtimeVoiceTests: XCTestCase {
    func testOffersOnlyModelsThatTakeTextAndSpeak() throws {
        let models = try OpenRouterRealtime.parseModels(Data(#"""
        {"data":[
        {"id":"openai/gpt-realtime-2.1","name":"OpenAI: GPT Realtime 2.1","input_modalities":[{"type":"audio"},{"type":"text"}],"output_modalities":[{"type":"audio","supported_parameters":{}}],"endpoints":[{"event_schema":"openai_realtime"}]},
        {"id":"inworld/tts","name":"Inworld: TTS","input_modalities":[{"type":"text"}],"output_modalities":[{"type":"audio","supported_parameters":{"create":{"properties":{"voiceId":{"values":["Abby"]}}}}}],"endpoints":[{"event_schema":"inworld_tts"}]},
        {"id":"meta/muse","input_modalities":[{"type":"audio"}],"output_modalities":[{"type":"audio"}],"endpoints":[{"event_schema":"openai_realtime"}]},
        {"id":"openai/gpt-live-1","input_modalities":[{"type":"text"}],"output_modalities":[{"type":"audio"}],"endpoints":[{"event_schema":"gpt_live"}]},
        {"id":"elevenlabs/scribe","input_modalities":[{"type":"audio"}],"output_modalities":[{"type":"transcription"}],"endpoints":[{"event_schema":"elevenlabs_scribe"}]}
        ]}
        """#.utf8))
        XCTAssertEqual(models.map(\.id), ["inworld/tts", "openai/gpt-realtime-2.1"])
        XCTAssertEqual(models.map(\.realtime), [.inworld, .openAI])
        XCTAssertEqual(models[0].voices, ["Abby"])
        XCTAssertEqual(models[1].voices.first, "marin")
        XCTAssertEqual(models[0].summary, "Inworld · Realtime · 1 voice")
    }

    func testRealtimeSettingsSurviveARoundTripAndOnlyCountForOpenRouter() throws {
        var settings = SpeechSettings()
        settings.provider = .openRouter
        XCTAssertNil(settings.realtime)
        settings.openRouterRealtimeSchema = "inworld_tts"
        XCTAssertEqual(try JSONDecoder().decode(SpeechSettings.self, from: JSONEncoder().encode(settings)).realtime, .inworld)
        settings.provider = .system
        XCTAssertNil(settings.realtime)
    }

    func testMessages() throws {
        var settings = SpeechSettings()
        settings.openRouterTTSModel = "openai/gpt-realtime-2.1"
        settings.openRouterTTSVoice = "marin"
        XCTAssertEqual(OpenRouterRealtime.opening("Hi", settings: settings, schema: .openAI).compactMap { $0["type"] as? String },
                       ["session.update", "conversation.item.create", "response.create"])
        XCTAssertEqual(OpenRouterRealtime.opening("Hi", settings: settings, schema: .inworld).compactMap(\.keys.first), ["create", "sendText", "flushContext", "closeContext"])
        let request = try OpenRouterRealtime.request(settings: settings, apiKey: " key ")
        XCTAssertEqual(request.url?.absoluteString, "wss://openrouter.ai/api/alpha/realtime?model=openai/gpt-realtime-2.1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer key")

        let long = String(repeating: "word ", count: 1_000)
        let pieces = OpenRouterRealtime.pieces(long)
        XCTAssertEqual(pieces.joined(), long)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 1_900 && $0.hasSuffix(" ") })
    }

    func testReadsEvents() {
        func read(_ json: String, _ schema: OpenRouterRealtime.Schema) -> OpenRouterRealtime.Event { OpenRouterRealtime.read(Data(json.utf8), schema: schema) }
        XCTAssertEqual(read(#"{"type":"response.output_audio.delta","delta":"AQI="}"#, .openAI), .audio(Data([1, 2])))
        XCTAssertEqual(read(#"{"type":"response.done","response":{"status":"completed"}}"#, .openAI), .finished)
        XCTAssertEqual(read(#"{"type":"response.done","response":{"status":"failed","status_details":{"error":{"message":"No"}}}}"#, .openAI), .failed("No"))
        XCTAssertEqual(read(#"{"type":"error","error":{"code":"session_option_ignored","message":"x"}}"#, .openAI), .other)
        XCTAssertEqual(read(#"{"type":"error","error":{"code":"unsupported_option","message":"Bad"}}"#, .openAI), .failed("Bad"))
        XCTAssertEqual(read(#"{"type":"openrouter.keepalive"}"#, .openAI), .other)
        XCTAssertEqual(read(#"{"result":{"audioChunk":{"audioContent":"AQI="}}}"#, .inworld), .audio(Data([1, 2])))
        XCTAssertEqual(read(#"{"result":{"contextClosed":{}}}"#, .inworld), .finished)
    }

    func testSamplesCutInHalfBetweenPiecesAreJoined() {
        var odd = Data()
        XCTAssertEqual(SpeechStreamPlayer.samples(Data([0, 0x40, 0]), odd: &odd), [0.5])
        XCTAssertEqual(SpeechStreamPlayer.samples(Data([0xC0]), odd: &odd), [-0.5])
        XCTAssertTrue(odd.isEmpty)
    }

    /// Silence, so nothing is heard: it ends by itself once everything queued has been played.
    @MainActor
    func testAStreamedReplyEndsOnceItHasBeenHeard() async throws {
        let ended = expectation(description: "ended")
        let began = Date()
        var took = 0.0
        let player = try SpeechStreamPlayer(sampleRate: 24_000, rate: 1) { error in
            XCTAssertNil(error)
            took = Date().timeIntervalSince(began)
            ended.fulfill()
        }
        for _ in 0..<5 { player.add(Data(repeating: 0, count: 9_600)) }
        player.complete()
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertGreaterThan(took, 0.8) // a second of sound
    }

    /// Every realtime model for real, saved as WAV files with what a transcriber heard. Uses the
    /// OpenRouter key saved in Settings and costs a few cents:
    /// `TEST_RUNNER_SKYFALL_REALTIME=<folder to write to>`.
    @MainActor
    func testEveryRealModel() async throws {
        guard let out = ProcessInfo.processInfo.environment["SKYFALL_REALTIME"] else { throw XCTSkip("only on request") }
        guard let key = KeychainStore().read(account: SkyfallStore.openRouterAccount), !key.isEmpty else { throw XCTSkip("no OpenRouter key") }
        let only = ProcessInfo.processInfo.environment["SKYFALL_REALTIME_ONLY"]
        let text = "Should I send it to Anna, or wait until Ben replies? Tell me the capital of France."
        let models = try await OpenRouterRealtime.fetchModels(apiKey: key).filter { only.map($0.id.contains) ?? true }
        // One at a time: OpenRouter holds back credit for each open session.
        var lines: [String] = []
        for model in models { lines.append(await Self.hear(model, saying: text, key: key, out: out)) }
        let report = lines.sorted().joined(separator: "\n")
        try report.write(toFile: out + "/report.txt", atomically: true, encoding: .utf8)
        XCTAssertFalse(report.contains("FAILED"), report)
    }

    private static func hear(_ model: OpenRouterTTSModel, saying text: String, key: String, out: String) async -> String {
        var settings = SpeechSettings()
        settings.provider = .openRouter
        settings.openRouterTTSModel = model.id
        settings.openRouterTTSVoice = model.voices.dropFirst().first ?? ""
        let began = Date()
        var first: Double?, sound = Data()
        do {
            for try await piece in try OpenRouterRealtime.speak(text, settings: settings, schema: model.realtime!, apiKey: key) {
                if first == nil { first = Date().timeIntervalSince(began) }
                sound += piece
            }
        } catch {
            return "\(model.id): FAILED after \(sound.count) bytes: \(TTSService.friendlyMessage(for: error, provider: .openRouter))"
        }
        let whole = Date().timeIntervalSince(began)
        let wav = TTSService.wrapPCMAsWAV(sound, sampleRate: OpenRouterRealtime.sampleRate)
        try? wav.write(to: URL(fileURLWithPath: out).appendingPathComponent(model.id.replacingOccurrences(of: "/", with: "_") + ".wav"))
        let heard = (try? await transcribe(wav, key: key)) ?? "(couldn't transcribe)"
        return String(format: "%@ [%@]: first %.2f s, all %.2f s, %.1f s long: ", model.id, settings.openRouterTTSVoice, first ?? -1, whole, Double(sound.count) / 48_000) + heard
    }

    private static func transcribe(_ wav: Data, key: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": "elevenlabs/scribe-v3", "input_audio": ["data": wav.base64EncodedString(), "format": "wav"]])
        let (data, _) = try await URLSession.shared.data(for: request)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["text"] as? String ?? String(decoding: data.prefix(300), as: UTF8.self)
    }
}
