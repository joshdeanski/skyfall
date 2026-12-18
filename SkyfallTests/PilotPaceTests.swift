import WebKit
import XCTest
@testable import Skyfall

/// How long real models take to start doing something, on pictures of the practice pages. Only on
/// request: `TEST_RUNNER_PILOT_SPEED=<file to write to>`.
@MainActor
final class PilotPaceTests: XCTestCase {
    private struct Shot { var name: String, said: String, jpeg: Data, target: CGRect? }

    /// A page as it would look on a 1280 pixel wide screen, and where the right first click is.
    private func shot(_ path: String, _ said: String, target script: String, port: UInt16, server: PilotTrialServer) async throws -> Shot {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720)), run = UUID().uuidString
        view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(path)\(path.contains("?") ? "&" : "?")run=\(run)")!))
        for _ in 0..<200 where server.state(of: run).isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        try await Task.sleep(for: .milliseconds(200))
        let image = try await view.takeSnapshot(configuration: nil)
        let box = try await view.callAsyncJavaScript("const r=(\(script)).getBoundingClientRect();return [r.left,r.top,r.width,r.height]", contentWorld: .page) as? [Double]
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scaled = try XCTUnwrap(PilotFrameEncoder.scale(cg, to: CGSize(width: 1280, height: 720)))
        return Shot(name: path, said: said, jpeg: try XCTUnwrap(PilotFrameEncoder.jpegData(scaled, quality: 0.65)), target: box.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) })
    }

    func testHowSoonEachModelActs() async throws {
        guard let out = ProcessInfo.processInfo.environment["PILOT_SPEED"] else { throw XCTSkip("only on request") }
        let (provider, key) = try PilotWriterTests.claude()
        let pages = try XCTUnwrap(Bundle.main.url(forResource: "pages", withExtension: nil, subdirectory: "PilotTest"))
        let server = try XCTUnwrap(PilotTrialServer(folder: pages)), found = await server.port(), port = try XCTUnwrap(found)
        defer { server.stop() }
        let shots = try await [
            shot("mail", "Draft an email to Priya, subject lunch.", target: "document.querySelector('#compose')", port: port, server: server),
            shot("settings", "Turn on dark mode and turn the notifications off.", target: "document.querySelector('.sw')", port: port, server: server),
            shot("chat", "Write Sam a message saying I'll be ten minutes late, but don't send it yet.", target: "document.querySelector('#box')", port: port, server: server)
        ]
        var report: [String] = []
        let setups: [(String, String, AnthropicThinking)] = [("sonnet off", "claude-sonnet-5-5", .off), ("haiku off", "claude-haiku-5-5", .off), ("sonnet low", "claude-sonnet-5-5", .adaptive(effort: "low")), ("opus low", "claude-opus-5-5", .off)]
        for (name, model, thinking) in setups {
            var firsts: [Double] = [], right = 0
            for round in 0..<2 {
                for shot in shots {
                    var request = ChatRequest(provider: provider, modelID: model, systemPrompt: PilotClaudeBrain.system,
                                              messages: [APIMessage(role: .user, text: "App in front: Browser (window “\(shot.name)”).\n\nThe user says: \(shot.said)", images: [APIImage(data: shot.jpeg, mimeType: "image/jpeg")])],
                                              effort: .auto, webSearch: false, apiKey: key, customHeaders: [], stream: true, tools: PilotClaudeBrain.tools(pauses: false, helped: true))
                    request.anthropicTools = [PilotClaudeBrain.computerToolset(helped: true)]
                    request.cacheSystemPrompt = true
                    request.anthropicThinking = thinking
                    let began = Date()
                    var event1: Double?, call1: Double?, calls: [String] = [], usage = TokenUsage(inputTokens: 0, outputTokens: 0), words = ""
                    for try await event in PilotClaudeBrain.sharedClient.streamChat(request) {
                        if event1 == nil { event1 = Date().timeIntervalSince(began) }
                        switch event {
                        case .toolCalls(let new):
                            if call1 == nil { call1 = Date().timeIntervalSince(began) }
                            calls += new.map { "\($0.name) \($0.arguments)" }
                        case .text(let more): words += more
                        case .usage(let new): usage.inputTokens = max(usage.inputTokens, new.inputTokens); usage.outputTokens = max(usage.outputTokens, new.outputTokens); usage.cachedTokens = new.cachedTokens ?? usage.cachedTokens
                        default: break
                        }
                    }
                    let all = Date().timeIntervalSince(began)
                    var hit = false
                    if let first = calls.first, let target = shot.target {
                        let numbers = first.matches(of: /-?\d+(?:\.\d+)?/).compactMap { Double($0.output) }
                        hit = first.contains("click") && numbers.count >= 2 && target.insetBy(dx: -3, dy: -3).contains(CGPoint(x: numbers[0], y: numbers[1]))
                    }
                    right += hit ? 1 : 0
                    if let call1 { firsts.append(call1) }
                    report.append(String(format: "%@ · %@ #%d · first event %.2f · first action %.2f · all %.2f · in %d cached %d out %d · %@", name, shot.name, round, event1 ?? -1, call1 ?? -1, all, usage.inputTokens, usage.cachedTokens ?? 0, usage.outputTokens, hit ? "hit" : "no hit") + (words.isEmpty ? "" : " · said “\(words.prefix(80))”") + "\n      " + calls.joined(separator: " | ").prefix(420))
                    try report.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                }
            }
            firsts.sort()
            report.append("== \(name): first click right \(right) of \(shots.count * 2) · first action median \(String(format: "%.2f", firsts[firsts.count / 2])), slowest \(String(format: "%.2f", firsts.last!))")
            try report.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
