import Foundation

enum PilotPointerSpeed: String, Codable, CaseIterable, Identifiable, Sendable {
    case relaxed, normal, fast, instant

    var id: String { rawValue }

    var title: String {
        switch self {
        case .relaxed: "Relaxed"
        case .normal: "Normal"
        case .fast: "Fast"
        case .instant: "Instant"
        }
    }

    /// Points per second; 0 jumps.
    var pointsPerSecond: Double {
        switch self {
        case .relaxed: 1300
        case .normal: 3200
        case .fast: 5200
        case .instant: 0
        }
    }
}

/// When Pilot listens.
enum PilotListening: String, CaseIterable, Identifiable, Sendable {
    case always, whileHeld, onRequest, typeOnly

    var id: String { rawValue }

    func title(shortcut: String) -> String {
        switch self {
        case .always: "All the time Skyfall is open"
        case .whileHeld: "Only while I hold \(shortcut)"
        case .onRequest: "Only after I click the mic button"
        case .typeOnly: "Never: I only type"
        }
    }

    /// Whether the microphone opens by itself when Pilot does.
    var opensByItself: Bool { self == .always || self == .whileHeld }
}

struct PilotSettings: Codable, Equatable, Sendable {
    var pointerSpeed: PilotPointerSpeed = .normal
    var confirmationSeconds: Double = 3
    var safetyPauses = true
    var speakReplies = false
    /// Talking while a reply is read out stops it, so it can be interrupted.
    var stopsSpeakingWhenITalk = true
    /// What's said is typed into the text box that has the keyboard, and "write down what I say" starts
    /// dictation. Off: everything said is a request to Skyfall, which types only when asked to type
    /// something. Off by default: it took over every text box and only "stop dictating" ended it
    /// (19 December 2026).
    var typesWhatISay = false
    var showTimings = false
    var hotKey: PilotHotKey.Shortcut = .default
    var claudeModel: String = "claude-sonnet-5-5"
    /// Through an API key, or through Claude Code's own sign-in.
    var claudeAccess: PilotClaudeAccess = .apiKey
    var alwaysListen = true
    /// Hold the shortcut to talk, let go to send. For rooms with other people or noise in them.
    var holdToTalk = false
    /// The microphone is never used: everything is typed.
    var typeOnly = false
    var listening: PilotListening {
        get { typeOnly ? .typeOnly : holdToTalk ? .whileHeld : alwaysListen ? .always : .onRequest }
        set { typeOnly = newValue == .typeOnly; holdToTalk = newValue == .whileHeld; alwaysListen = newValue == .always }
    }
    /// The language the user talks to Pilot in, such as "en". Empty means Auto.
    var language = ""
    /// Names, addresses and other words the user says that speech engines get wrong, with commas between.
    var names = ""
    var listOfNames: [String] { names.split { $0 == "," || $0.isNewline }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var cursorEffects = false
    var edgeGlow = false
    /// The pill and its reply card stay on screen but are left out of screenshots and screen
    /// recordings, by apps that respect a window asking not to be captured (`sharingType`).
    var hideFromCaptures = false
    /// The voice replies are read out in, when `speakReplies` is on.
    var speech = SpeechSettings()

    static let defaultsKey = "pilotSettings"

    static func load(_ defaults: UserDefaults = .standard) -> PilotSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode(PilotSettings.self, from: data) else { return PilotSettings() }
        return settings
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PilotSettings()
        pointerSpeed = (try? c.decode(PilotPointerSpeed.self, forKey: .pointerSpeed)) ?? defaults.pointerSpeed
        confirmationSeconds = (try? c.decode(Double.self, forKey: .confirmationSeconds)) ?? defaults.confirmationSeconds
        safetyPauses = (try? c.decode(Bool.self, forKey: .safetyPauses)) ?? defaults.safetyPauses
        speakReplies = (try? c.decode(Bool.self, forKey: .speakReplies)) ?? defaults.speakReplies
        stopsSpeakingWhenITalk = (try? c.decode(Bool.self, forKey: .stopsSpeakingWhenITalk)) ?? defaults.stopsSpeakingWhenITalk
        typesWhatISay = (try? c.decode(Bool.self, forKey: .typesWhatISay)) ?? defaults.typesWhatISay
        showTimings = (try? c.decode(Bool.self, forKey: .showTimings)) ?? defaults.showTimings
        hotKey = (try? c.decode(PilotHotKey.Shortcut.self, forKey: .hotKey)) ?? defaults.hotKey
        claudeModel = (try? c.decode(String.self, forKey: .claudeModel)) ?? defaults.claudeModel
        claudeAccess = (try? c.decode(PilotClaudeAccess.self, forKey: .claudeAccess)) ?? defaults.claudeAccess
        alwaysListen = (try? c.decode(Bool.self, forKey: .alwaysListen)) ?? defaults.alwaysListen
        holdToTalk = (try? c.decode(Bool.self, forKey: .holdToTalk)) ?? defaults.holdToTalk
        typeOnly = (try? c.decode(Bool.self, forKey: .typeOnly)) ?? defaults.typeOnly
        language = (try? c.decode(String.self, forKey: .language)) ?? defaults.language
        names = (try? c.decode(String.self, forKey: .names)) ?? defaults.names
        cursorEffects = (try? c.decode(Bool.self, forKey: .cursorEffects)) ?? defaults.cursorEffects
        edgeGlow = (try? c.decode(Bool.self, forKey: .edgeGlow)) ?? defaults.edgeGlow
        hideFromCaptures = (try? c.decode(Bool.self, forKey: .hideFromCaptures)) ?? defaults.hideFromCaptures
        speech = (try? c.decode(SpeechSettings.self, forKey: .speech)) ?? defaults.speech
    }
}
