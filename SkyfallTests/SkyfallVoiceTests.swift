import XCTest
@testable import Skyfall

/// The voice replies are read out in: its settings, and the requests to ElevenLabs and OpenRouter,
/// built but never sent.
final class SkyfallVoiceTests: XCTestCase {
    func testSettingsSurviveARoundTripAndOlderSettingsStillLoad() throws {
        var settings = PilotSettings()
        settings.speech.provider = .elevenLabs
        settings.speech.elevenLabsVoiceID = "voice-1"
        settings.speech.elevenLabsStability = 0.3
        settings.speech.openRouterTTSModel = "vendor/tts"
        settings.speech.openRouterPlaybackRate = 1.25
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.speech, settings.speech)

        // Saved before there was a voice: the defaults.
        let old = try JSONDecoder().decode(PilotSettings.self, from: Data(#"{"speakReplies": true}"#.utf8))
        XCTAssertTrue(old.speakReplies)
        XCTAssertEqual(old.speech, SpeechSettings())
        XCTAssertEqual(old.speech.provider, .system)
    }

    func testAMissingOrUnknownVoiceSettingKeepsItsDefault() throws {
        let json = #"{"provider": "somethingNew", "elevenLabsSpeed": "fast", "elevenLabsVoiceID": "abc"}"#
        let speech = try JSONDecoder().decode(SpeechSettings.self, from: Data(json.utf8))
        XCTAssertEqual(speech.provider, .system)
        XCTAssertEqual(speech.elevenLabsSpeed, 1.0)
        XCTAssertEqual(speech.elevenLabsVoiceID, "abc")
        XCTAssertEqual(speech.elevenLabsModelID, TTSService.elevenLabsDefaultModel)
    }

    func testElevenLabsRequest() throws {
        var settings = SpeechSettings()
        settings.provider = .elevenLabs
        settings.elevenLabsVoiceID = "voice-1"
        settings.elevenLabsSpeed = 3 // kept to what ElevenLabs takes
        let request = try TTSService.makeElevenLabsRequest(text: "Hello there", settings: settings, apiKey: " test-key ")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.elevenlabs.io/v1/text-to-speech/voice-1?output_format=mp3_44100_128")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "Hello there")
        XCTAssertEqual(body["model_id"] as? String, TTSService.elevenLabsDefaultModel)
        let voice = try XCTUnwrap(body["voice_settings"] as? [String: Any])
        XCTAssertEqual(voice["speed"] as? Double, 1.2)
        XCTAssertEqual(voice["use_speaker_boost"] as? Bool, true)
    }

    func testNoKeyOrNoVoiceIsNotConfigured() {
        var settings = SpeechSettings()
        settings.elevenLabsVoiceID = "voice-1"
        XCTAssertThrowsError(try TTSService.makeElevenLabsRequest(text: "Hi", settings: settings, apiKey: "  ")) { error in
            guard case .notConfigured = error as? TTSError else { return XCTFail("\(error)") }
        }
        settings.elevenLabsVoiceID = ""
        XCTAssertThrowsError(try TTSService.makeElevenLabsRequest(text: "Hi", settings: settings, apiKey: "test-key"))
        XCTAssertThrowsError(try TTSService.makeOpenRouterTTSRequest(text: "Hi", settings: SpeechSettings(), apiKey: "test-key"))
    }

    func testOpenRouterRequest() throws {
        var settings = SpeechSettings()
        settings.provider = .openRouter
        settings.openRouterTTSModel = "vendor/tts"
        settings.openRouterTTSVoice = "af_bella"
        settings.openRouterTTSFormat = "ogg" // not one it asks for
        settings.openRouterTTSSpeed = 1.5
        settings.openRouterTTSInstructions = "Warmly"
        let request = try TTSService.makeOpenRouterTTSRequest(text: "Hello", settings: settings, apiKey: "test-key")
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/audio/speech")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "vendor/tts")
        XCTAssertEqual(body["input"] as? String, "Hello")
        XCTAssertEqual(body["voice"] as? String, "af_bella")
        XCTAssertEqual(body["response_format"] as? String, "mp3")
        XCTAssertEqual(body["speed"] as? Double, 1.5)
        XCTAssertEqual(body["instructions"] as? String, "Warmly")
    }

    func testPCMIsWrappedAsWAV() {
        let wav = TTSService.wrapPCMAsWAV(Data(repeating: 0, count: 100), sampleRate: 24_000, channels: 1)
        XCTAssertEqual(wav.count, 144)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(PCMFormat.parse(contentType: "audio/pcm;rate=16000;channels=2"), PCMFormat(sampleRate: 16_000, channels: 2))
    }

    func testParsesVoicesAndModels() throws {
        let voices = try TTSService.parseElevenLabsVoices(Data(#"{"voices":[{"voice_id":"b","name":"Zed"},{"voice_id":"a","name":"Amy","labels":{"accent":"british"}}]}"#.utf8))
        XCTAssertEqual(voices.map(\.id), ["a", "b"])
        XCTAssertEqual(voices.first?.subtitle, "British")
        let models = try TTSService.parseOpenRouterTTSModels(Data(#"""
        {"data":[{"id":"vendor/tts","name":"Vendor: Speech","output_modalities":[{"type":"speech","supported_parameters":{"voice":{"values":["en_paul_happy"]},"speed":{"min":0.5,"max":2},"response_format":{"values":["wav","pcm"]}}}]}]}
        """#.utf8))
        XCTAssertEqual(models.first?.shortName, "Speech")
        XCTAssertEqual(models.first?.preferredFormat, "wav")
        XCTAssertEqual(models.first?.supportsSpeed, true)
        XCTAssertEqual(OpenRouterTTSModel.friendlyVoiceName("en_paul_happy"), "Paul Happy")
    }

    /// Nothing is Skyfall's own echo before it has said anything. Its words only count while they're
    /// heard, because a short answer in a question's own words ("Anna") looks just like its echo.
    @MainActor
    func testNothingIsAnEchoBeforeSkyfallHasSpoken() {
        let speaker = SpeechSpeaker()
        XCTAssertEqual(speaker.words(heardSince: Date()), [])
        let words = PilotEchoFilter.words("Should I send it to Anna or Ben?")
        XCTAssertTrue(PilotEchoFilter.isEcho("send it to Anna or Ben", recentSystemSpeech: words))
        XCTAssertTrue(PilotEchoFilter.isEcho("Anna", recentSystemSpeech: words))
    }
}
