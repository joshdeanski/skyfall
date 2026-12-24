import Foundation

/// Who reads Skyfall's replies out loud.
enum SpeechProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case elevenLabs
    case openRouter
    /// The Mac's own voice (`AVSpeechSynthesizer`). Also what's used when another provider can't speak.
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .openRouter: "OpenRouter"
        case .system: "Mac"
        }
    }

    /// For the session log and messages: "ElevenLabs", "OpenRouter", "the Mac's own voice".
    var name: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .openRouter: "OpenRouter"
        case .system: "the Mac's own voice"
        }
    }
}

/// The voice Skyfall reads its replies in. Kept in `PilotSettings.speech`; the API keys are in the Keychain.
struct SpeechSettings: Codable, Equatable, Sendable {
    var provider: SpeechProvider = .system

    /// The Mac's voice, by `AVSpeechSynthesisVoice.identifier`. Empty: the one in System Settings → Spoken Content.
    var systemVoiceID = ""

    // ElevenLabs (`/v1/text-to-speech/{voice}`)
    var elevenLabsVoiceID = ""
    var elevenLabsVoiceName = ""
    var elevenLabsModelID = TTSService.elevenLabsDefaultModel
    var elevenLabsStability = 0.5
    var elevenLabsSimilarity = 0.75
    var elevenLabsStyle = 0.0
    var elevenLabsSpeed = 1.0
    var elevenLabsSpeakerBoost = true

    // OpenRouter text-to-speech (`/api/v1/audio/speech`)
    var openRouterTTSModel = ""
    var openRouterTTSModelName = ""
    var openRouterTTSVoice = ""
    var openRouterTTSVoiceName = ""
    var openRouterTTSFormat = "mp3"
    var openRouterTTSSpeed = 1.0
    /// The speed played back at, for an OpenRouter model that doesn't take a speed itself.
    var openRouterPlaybackRate = 1.0
    var openRouterTTSInstructions = ""
    /// The events the chosen OpenRouter model speaks when it's a realtime one (`OpenRouterRealtime.Schema`).
    /// Empty for an ordinary text-to-speech model.
    var openRouterRealtimeSchema = ""

    var realtime: OpenRouterRealtime.Schema? {
        provider == .openRouter ? OpenRouterRealtime.Schema(rawValue: openRouterRealtimeSchema) : nil
    }

    init() {}

    /// A setting that's missing or can't be read keeps its default, so older settings still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SpeechSettings()
        provider = (try? c.decode(SpeechProvider.self, forKey: .provider)) ?? d.provider
        systemVoiceID = (try? c.decode(String.self, forKey: .systemVoiceID)) ?? d.systemVoiceID
        elevenLabsVoiceID = (try? c.decode(String.self, forKey: .elevenLabsVoiceID)) ?? d.elevenLabsVoiceID
        elevenLabsVoiceName = (try? c.decode(String.self, forKey: .elevenLabsVoiceName)) ?? d.elevenLabsVoiceName
        elevenLabsModelID = (try? c.decode(String.self, forKey: .elevenLabsModelID)) ?? d.elevenLabsModelID
        elevenLabsStability = (try? c.decode(Double.self, forKey: .elevenLabsStability)) ?? d.elevenLabsStability
        elevenLabsSimilarity = (try? c.decode(Double.self, forKey: .elevenLabsSimilarity)) ?? d.elevenLabsSimilarity
        elevenLabsStyle = (try? c.decode(Double.self, forKey: .elevenLabsStyle)) ?? d.elevenLabsStyle
        elevenLabsSpeed = (try? c.decode(Double.self, forKey: .elevenLabsSpeed)) ?? d.elevenLabsSpeed
        elevenLabsSpeakerBoost = (try? c.decode(Bool.self, forKey: .elevenLabsSpeakerBoost)) ?? d.elevenLabsSpeakerBoost
        openRouterTTSModel = (try? c.decode(String.self, forKey: .openRouterTTSModel)) ?? d.openRouterTTSModel
        openRouterTTSModelName = (try? c.decode(String.self, forKey: .openRouterTTSModelName)) ?? d.openRouterTTSModelName
        openRouterTTSVoice = (try? c.decode(String.self, forKey: .openRouterTTSVoice)) ?? d.openRouterTTSVoice
        openRouterTTSVoiceName = (try? c.decode(String.self, forKey: .openRouterTTSVoiceName)) ?? d.openRouterTTSVoiceName
        openRouterTTSFormat = (try? c.decode(String.self, forKey: .openRouterTTSFormat)) ?? d.openRouterTTSFormat
        openRouterTTSSpeed = (try? c.decode(Double.self, forKey: .openRouterTTSSpeed)) ?? d.openRouterTTSSpeed
        openRouterPlaybackRate = (try? c.decode(Double.self, forKey: .openRouterPlaybackRate)) ?? d.openRouterPlaybackRate
        openRouterTTSInstructions = (try? c.decode(String.self, forKey: .openRouterTTSInstructions)) ?? d.openRouterTTSInstructions
        openRouterRealtimeSchema = (try? c.decode(String.self, forKey: .openRouterRealtimeSchema)) ?? d.openRouterRealtimeSchema
    }
}
