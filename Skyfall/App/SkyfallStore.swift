import AppKit
import Foundation
import Observation

/// What the rest of Skyfall needs from the app: the Anthropic key, and a way to open Settings.
/// Claude is the only model provider; keys live in the Keychain, never in files or defaults.
@MainActor
@Observable
final class SkyfallStore {
    static let shared = SkyfallStore()

    /// Anthropic's Messages API. Skyfall's engine is built on Claude's computer-use tools.
    static let anthropic = Provider(
        id: UUID(uuidString: "5C1FA11A-0000-4000-8000-000000000001")!,
        kind: .custom,
        name: "Anthropic",
        baseURL: "https://api.anthropic.com/v1",
        apiFormat: .anthropic,
        reasoningStyle: .none,
        createdAt: Date(timeIntervalSince1970: 0)
    )
    static let anthropicAccount = "apikey.anthropic"
    /// Keys for reading replies out loud (Settings → Voice).
    static let elevenLabsAccount = "apikey.elevenlabs"
    static let openRouterAccount = "apikey.openrouter"

    var providers: [Provider] { [Self.anthropic] }
    private(set) var hasAnthropicKey: Bool
    @ObservationIgnored private var anthropicKey: String
    private(set) var hasElevenLabsKey: Bool
    private(set) var hasOpenRouterKey: Bool
    @ObservationIgnored private(set) var elevenLabsKey: String
    @ObservationIgnored private(set) var openRouterKey: String

    /// Set by the app delegate: shows the Settings window at a section.
    @ObservationIgnored var showSettings: (SettingsSection) -> Void = { _ in }

    private init() {
        anthropicKey = KeychainStore().read(account: Self.anthropicAccount) ?? ""
        hasAnthropicKey = !anthropicKey.isEmpty
        elevenLabsKey = KeychainStore().read(account: Self.elevenLabsAccount) ?? ""
        hasElevenLabsKey = !elevenLabsKey.isEmpty
        openRouterKey = KeychainStore().read(account: Self.openRouterAccount) ?? ""
        hasOpenRouterKey = !openRouterKey.isEmpty
    }

    func apiKey(for providerID: UUID) -> String { providerID == Self.anthropic.id ? anthropicKey : "" }

    func headers(for providerID: UUID) -> [HeaderField] { [] }

    @discardableResult
    func saveAnthropicKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KeychainStore().save(trimmed, account: Self.anthropicAccount) else { return false }
        anthropicKey = trimmed
        hasAnthropicKey = !trimmed.isEmpty
        return true
    }

    /// Saves the ElevenLabs key in the Keychain; an empty one removes it.
    @discardableResult
    func saveElevenLabsKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KeychainStore().save(trimmed, account: Self.elevenLabsAccount) else { return false }
        elevenLabsKey = trimmed
        hasElevenLabsKey = !trimmed.isEmpty
        return true
    }

    /// Saves the OpenRouter key in the Keychain; an empty one removes it.
    @discardableResult
    func saveOpenRouterKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KeychainStore().save(trimmed, account: Self.openRouterAccount) else { return false }
        openRouterKey = trimmed
        hasOpenRouterKey = !trimmed.isEmpty
        return true
    }

    /// The keys the voice providers need to read replies out loud.
    var speechKeys: SpeechSpeaker.Keys { SpeechSpeaker.Keys(elevenLabs: elevenLabsKey, openRouter: openRouterKey) }

    func openSettings(section: SettingsSection = .general) {
        showSettings(section)
    }
}

/// The sections of the Settings window, listed in its sidebar.
enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general, pilot, voice, look
    /// Older callers opened Pilot's own page; in Skyfall that's the main one.
    static let main = SettingsSection.general

    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "General"
        case .pilot: "Listening & Behaviour"
        case .voice: "Voice"
        case .look: SkyfallDeveloper.isOn ? "Look & Logs" : "Look"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .pilot: "waveform"
        case .voice: "speaker.wave.2.fill"
        case .look: "sparkles"
        }
    }
}
