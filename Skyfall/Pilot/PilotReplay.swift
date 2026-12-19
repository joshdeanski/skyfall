import AppKit
import Foundation

/// For measuring, on request (`-pilotReplay <spec.json>`): Claude's first reply to real requests and
/// screenshots, sent exactly as a job's first step is, with nothing carried out. Writes what Claude
/// called and how long it took next to the spec, then quits. Spec: `[{"said": "…", "image": "/path.jpg"}]`;
/// `-pilotReplayTimes N` repeats each, `-pilotReplayThinking off` turns thinking off.
@MainActor
enum PilotReplay {
    struct Case: Codable { var said: String; var image: String }
    struct Outcome: Codable {
        var said: String
        var calls: [String]
        var firstTokenMs: Int?
        var firstCallMs: Int?
        var totalMs: Int
        var error: String?
    }

    static func run(spec: String, times: Int, thinkingOff: Bool, configuration: PilotClaudeBrain.Configuration) async {
        var outcomes: [Outcome] = []
        let cases = (try? JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: spec)))) ?? []
        for item in cases {
            guard let picture = try? Data(contentsOf: URL(fileURLWithPath: item.image)) else { continue }
            for _ in 0..<max(1, times) {
                outcomes.append(await PilotClaudeBrain.firstReply(configuration: configuration, said: item.said, picture: picture, thinkingOff: thinkingOff))
                let out = URL(fileURLWithPath: spec + ".out.json")
                try? JSONEncoder().encode(outcomes).write(to: out)
            }
        }
        NSApp.terminate(nil)
    }
}

extension PilotClaudeBrain {
    /// One first reply, read but not acted on.
    static func firstReply(configuration: Configuration, said: String, picture: Data, thinkingOff: Bool) async -> PilotReplay.Outcome {
        var request = ChatRequest(
            provider: configuration.provider, modelID: configuration.modelID, systemPrompt: system,
            messages: [APIMessage(role: .user, text: "App in front: (as on screen).\n\nThe user says: " + said, images: [APIImage(data: picture, mimeType: "image/jpeg")])],
            effort: .auto, webSearch: false, apiKey: configuration.apiKey, customHeaders: configuration.headers, stream: true,
            tools: tools(pauses: false, helped: true)
        )
        request.anthropicTools = [computerToolset(helped: true)]
        request.cacheSystemPrompt = true
        request.anthropicThinking = thinkingOff ? .off : thinking
        let clock = ContinuousClock(), start = clock.now
        var calls: [String] = [], firstToken: Int?, firstCall: Int?
        do {
            for try await event in sharedClient.streamChat(request) {
                if firstToken == nil { firstToken = (clock.now - start).milliseconds }
                if case .toolCalls(let new) = event {
                    if firstCall == nil { firstCall = (clock.now - start).milliseconds }
                    calls += new.map { call in
                        // Computer actions are named by their action.
                        if let data = call.arguments.data(using: .utf8), let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let action = input["action"] as? String { return action }
                        return call.name
                    }
                }
            }
            return .init(said: said, calls: calls, firstTokenMs: firstToken, firstCallMs: firstCall, totalMs: (clock.now - start).milliseconds)
        } catch {
            return .init(said: said, calls: calls, firstTokenMs: firstToken, firstCallMs: firstCall, totalMs: (clock.now - start).milliseconds, error: error.localizedDescription)
        }
    }
}
