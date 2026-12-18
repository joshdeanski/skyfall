import Foundation

// MARK: - Providers

enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case openRouter
    case local
    case custom

    var title: String {
        switch self {
        case .openRouter: "OpenRouter"
        case .local: "Local"
        case .custom: "Custom API"
        }
    }

    var symbol: String {
        switch self {
        case .openRouter: "arrow.triangle.branch"
        case .local: "desktopcomputer"
        case .custom: "plug"
        }
    }

    var defaultName: String { title }

    var defaultBaseURL: String {
        switch self {
        case .openRouter: "https://openrouter.ai/api/v1"
        case .local: "http://127.0.0.1:11434/v1"
        case .custom: ""
        }
    }

    var requiresAPIKey: Bool { self == .openRouter }
}

enum APIFormat: String, Codable, CaseIterable, Sendable {
    case openAI = "openai"
    case anthropic = "anthropic"

    var title: String {
        switch self {
        case .openAI: "OpenAI-compatible"
        case .anthropic: "Anthropic Messages"
        }
    }

    var endpointName: String {
        switch self {
        case .openAI: "chat/completions"
        case .anthropic: "messages"
        }
    }
}

enum ReasoningStyle: String, Codable, CaseIterable, Sendable {
    case openRouter
    case openAI
    case none

    var title: String {
        switch self {
        case .openRouter: "OpenRouter  ·  reasoning.effort"
        case .openAI: "OpenAI  ·  reasoning_effort"
        case .none: "Don't send a reasoning parameter"
        }
    }

    var shortTitle: String {
        switch self {
        case .openRouter: "reasoning.effort"
        case .openAI: "reasoning_effort"
        case .none: "Off"
        }
    }
}

struct HeaderField: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String = ""
    var value: String = ""
    var enabled: Bool = true
}

struct Provider: Identifiable, Codable, Hashable, Sendable {
    static let openRouterID = UUID(uuidString: "A0000000-0000-4000-8000-000000000001")!
    static let localID = UUID(uuidString: "A0000000-0000-4000-8000-000000000002")!

    var id: UUID
    var kind: ProviderKind
    var name: String
    var baseURL: String
    var apiFormat: APIFormat
    var reasoningStyle: ReasoningStyle
    var manualModelIDs: [String] = []
    /// Models picked to appear in the chat model selector. `nil` means not migrated yet.
    var visibleModelIDs: [String]? = nil
    var createdAt: Date = Date()

    var isBuiltIn: Bool { kind != .custom }

    var symbol: String {
        switch kind {
        case .openRouter: "arrow.triangle.branch"
        case .local: "desktopcomputer"
        case .custom: apiFormat == .anthropic ? "sparkle" : "plug"
        }
    }

    var displayBaseURL: String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "No endpoint set" : trimmed
    }

    /// The API root (ending in a version segment when one is implied) used to build endpoint URLs.
    var apiRoot: String { Provider.apiRoot(from: baseURL) }

    func endpointURL(_ path: String) -> URL? {
        let root = apiRoot
        guard !root.isEmpty else { return nil }
        return URL(string: root + "/" + path)
    }

    static func apiRoot(from raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        while value.hasSuffix("/") { value.removeLast() }

        for suffix in ["/chat/completions", "/messages", "/models"] where value.hasSuffix(suffix) {
            value.removeLast(suffix.count)
            break
        }
        while value.hasSuffix("/") { value.removeLast() }

        if let url = URL(string: value), url.scheme != nil, url.host != nil {
            let path = url.path
            if path.isEmpty || path == "/" {
                value += "/v1"
            }
        }
        return value
    }

    static var openRouter: Provider {
        Provider(
            id: openRouterID,
            kind: .openRouter,
            name: "OpenRouter",
            baseURL: ProviderKind.openRouter.defaultBaseURL,
            apiFormat: .openAI,
            reasoningStyle: .openRouter,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    static var local: Provider {
        Provider(
            id: localID,
            kind: .local,
            name: "Local",
            baseURL: ProviderKind.local.defaultBaseURL,
            apiFormat: .openAI,
            reasoningStyle: .none,
            createdAt: Date(timeIntervalSince1970: 1)
        )
    }
}

// MARK: - Reasoning

enum ReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case none
    case low
    case medium
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .none: "Off"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    var detail: String {
        switch self {
        case .auto: "Let the model decide"
        case .none: "Turn reasoning off"
        case .low: "Faster, lighter thinking"
        case .medium: "Balanced reasoning"
        case .high: "Deeper reasoning, slower"
        }
    }

    var apiValue: String? {
        switch self {
        case .auto: nil
        case .none: "none"
        case .low: "low"
        case .medium: "medium"
        case .high: "high"
        }
    }

    /// Whether the option can be sent through the given provider style.
    func isAvailable(for style: ReasoningStyle) -> Bool {
        style != .none
    }
}

// MARK: - Messages

enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
    case tool
}

struct TokenUsage: Codable, Hashable, Sendable {
    var inputTokens: Int
    var outputTokens: Int
    /// Prompt tokens served from the provider's prompt cache, when reported.
    var cachedTokens: Int? = nil
    /// Prompt tokens written to the provider's prompt cache on this request (Anthropic).
    var cacheWriteTokens: Int? = nil

    var totalTokens: Int { inputTokens + outputTokens }
}
