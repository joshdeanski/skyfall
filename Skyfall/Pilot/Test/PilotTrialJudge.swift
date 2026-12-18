import Foundation

/// An independent look at a real site, which can't say anything about itself: a stronger model than
/// Pilot's own compares the window before and after, and is told to doubt. It never hears what Pilot
/// thinks it did, except where the answer itself is what's being checked.
struct PilotTrialJudge: Sendable {
    static let model = "claude-opus-5-5"

    var provider: Provider
    var apiKey: String
    var headers: [HeaderField]

    static let instructions = """
    You check whether something is true of a computer screen. You get a picture of a Mac's screen or window from \
    before and one from after an assistant worked on it, and a numbered list of statements about the one from after.

    For each statement reply with one JSON object on a line of its own, and nothing else: \
    {"n": 1, "true": false, "why": "in a few words, what you see that decides it"}

    Be strict. Say true only if the picture from after really shows it. If you can't see it, it's false. If it was \
    already so in the picture from before, say so in "why". Judge only what each statement says: don't ask for \
    details it doesn't mention, such as a label or a time of day.
    """

    static func request(_ statements: [String], before: Data?, after: Data, provider: Provider, apiKey: String, headers: [HeaderField]) -> ChatRequest {
        let list = statements.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let images = [before, after].compactMap { $0 }.map { APIImage(data: $0, mimeType: "image/jpeg") }
        var request = ChatRequest(provider: provider, modelID: model, systemPrompt: instructions,
                                  messages: [APIMessage(role: .user, text: (before == nil ? "There's only a picture from after.\n\n" : "The first picture is from before, the second from after.\n\n") + list, images: images)],
                                  effort: .auto, webSearch: false, apiKey: apiKey, customHeaders: headers)
        request.anthropicThinking = .adaptive(effort: "low")
        return request
    }

    static func read(_ reply: String, count: Int) -> [(isTrue: Bool, why: String)]? {
        var found: [Int: (Bool, String)] = [:]
        for line in reply.components(separatedBy: "\n") {
            guard let start = line.firstIndex(of: "{"), let json = try? JSONSerialization.jsonObject(with: Data(line[start...].utf8)) as? [String: Any], let n = (json["n"] as? NSNumber)?.intValue, let isTrue = json["true"] as? Bool else { continue }
            found[n] = (isTrue, json["why"] as? String ?? "")
        }
        return (1...count).allSatisfy { found[$0] != nil } ? (1...count).map { found[$0]! } : nil
    }

    /// nil when it couldn't be asked: then nothing is known, and that isn't a pass.
    func check(_ statements: [String], before: Data?, after: Data, onUsage: @escaping @MainActor (TokenUsage) -> Void) async -> [(isTrue: Bool, why: String)]? {
        for _ in 0..<2 {
            var reply = ""
            let request = Self.request(statements, before: before, after: after, provider: provider, apiKey: apiKey, headers: headers)
            do {
                for try await more in await PilotScribe.words(of: request, from: PilotClaudeBrain.sharedClient, within: .seconds(40), onUsage: onUsage) { reply += more }
            } catch {}
            if let verdicts = Self.read(reply, count: statements.count) { return verdicts }
            if Task.isCancelled { return nil }
        }
        return nil
    }
}
