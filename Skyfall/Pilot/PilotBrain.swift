import Foundation

/// What a brain can ask the session to do. The session owns the screen, input and overlay.
@MainActor
protocol PilotRunContext: AnyObject {
    func setThinking(_ thinking: Bool)
    func record(_ timing: PilotTurnTiming)
    /// Text replies that aren't commands (shown in the bubble).
    func reply(_ text: String)
    /// Free-form detail for the session log (what the model saw and wrote).
    func trace(_ text: String)
    /// Something worth a line in the short log (a plan, what the model said).
    func note(_ text: String)
    /// What the model is about to see this step.
    func stepBegan(_ turn: Int, scene: PilotScene, frame: PilotEncodedFrame)
    /// Exactly what the model is sent this step.
    func recordInput(system: String, text: String, thinking: String)
    /// What a request used. `model` is empty when only the session knows which model it was.
    func recordUsage(_ usage: TokenUsage, model: String)
    /// Anything the user said or typed since the last step (consumed by this call).
    func takeSteering() -> [String]
    /// Whether the user has said anything that hasn't been handed over yet.
    var hasNewWords: Bool { get }
    /// Whether any of it means that what's being done now has to change: finish the action in hand,
    /// then look again with the new words. Anything else can wait for the end of the chain.
    var mustRethink: Bool { get }
    /// Returns when the next action may go ahead. Only waits while the user seems to be saying stop.
    func clearToAct() async
    /// Returns once it's known what everything said so far means.
    func wordsSorted() async
}

// Only for logging. What the user says has no default on purpose: there used to be one, the session
// forgot to provide its own, and for weeks nothing said mid-task ever interrupted anything.
extension PilotRunContext {
    func trace(_ text: String) {}
    func note(_ text: String) { trace(text) }
    func stepBegan(_ turn: Int, scene: PilotScene, frame: PilotEncodedFrame) {}
    func recordInput(system: String, text: String, thinking: String) {}
    func recordUsage(_ usage: TokenUsage, model: String) {}
}

/// What the user wants right now: the request, everything they added while Pilot worked, and
/// their answers to its questions. The model always gets all of it, so an answer ("Draw") is
/// never read against a request the user has already moved on from.
struct PilotTaskThread: Equatable, Sendable {
    private(set) var task = ""
    private(set) var question: String?

    /// A new request, or the answer to Pilot's question. Returns the task for the model.
    mutating func begin(_ text: String, isAnswer: Bool) -> String {
        if isAnswer, !task.isEmpty {
            if let question { task += "\nYou asked: " + question }
            task += PilotPrompt.answeredMarker + text
        } else {
            task = text
        }
        question = nil
        return task
    }

    /// Words said while Pilot was working.
    mutating func add(_ words: [String]) {
        guard !words.isEmpty else { return }
        task += PilotPrompt.addedMarker + words.joined(separator: " / ")
    }

    mutating func asked(_ question: String) { self.question = question }
}

/// How a run ended.
enum PilotOutcome: Equatable, Sendable {
    case done(String?)
    case asked(String)
    case stepLimit
    case failed(String)
}

struct PilotTurnTiming: Sendable, Equatable {
    var turn: Int
    var observeMs: Int
    var firstTokenMs: Int?
    var firstCommandMs: Int?
    var modelMs: Int
    var executeMs: Int
    var commands: Int
    /// From the first sign of thinking to the first word or tool call.
    var thinkingMs: Int? = nil

    var summary: String {
        var parts = ["turn \(turn)", "see \(observeMs)ms"]
        if let firstTokenMs { parts.append("first token \(firstTokenMs)ms") }
        if let firstCommandMs { parts.append("first action \(firstCommandMs)ms") }
        parts.append("model \(modelMs)ms")
        if let thinkingMs { parts.append("thinking \(thinkingMs)ms") }
        parts.append("act \(executeMs)ms")
        parts.append("\(commands) cmds")
        return parts.joined(separator: " · ")
    }
}

@MainActor
protocol PilotBrain: AnyObject {
    /// Works on `task` until done, asked, cancelled or out of steps. `history` carries earlier
    /// requests and results in this session, so follow-ups ("now send it") have context.
    func run(task: String, history: [String], context: PilotRunContext) async throws -> PilotOutcome
}

// MARK: - Prompt

enum PilotPrompt {
    /// The newest thing the user said in a task string built from several messages.
    static let addedMarker = "\nThe user just added (newest last, follow it over anything earlier): "
    static let answeredMarker = "\nThe user answered: "

    static func latestRequest(in task: String) -> String {
        let markers = [addedMarker, answeredMarker]
        var latest = task
        for marker in markers {
            if let range = latest.range(of: marker, options: .backwards) {
                latest = String(latest[range.upperBound...])
            }
        }
        return latest.components(separatedBy: " / ").last ?? latest
    }
}

extension Duration {
    var milliseconds: Int {
        Int(components.seconds * 1000) + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
