import CoreGraphics
import Foundation

/// Turns what happens in a session into the short log: one block per request (what was asked,
/// what each step did and how Pilot knows it worked) and a table of every request at the end.
@MainActor
final class PilotSessionRecorder {
    /// What an action was aimed at, to notice the same thing being done twice.
    struct ActionKey: Equatable {
        var kind: String
        var points: [CGPoint] = []

        /// The same action at (nearly) the same place: a redrawn line is never pixel-identical.
        func isRepeat(of other: ActionKey) -> Bool {
            kind == other.kind && points.count == other.points.count
                && zip(points, other.points).allSatisfy { abs($0.x - $1.x) <= 8 && abs($0.y - $1.y) <= 8 }
        }
    }

    struct Request {
        var number: Int
        var words: String
        var began: Date
        var steps = 0
        var lookMs = 0, modelMs = 0, thinkingMs = 0, actMs = 0, waitMs = 0
        var failed = 0, repeated = 0, added = 0
        var newTokens = 0, writtenTokens = 0, cachedTokens = 0, outputTokens = 0
        var dollars: Double? = 0
        var isAnswer = false
        var similarTo: Int?
        var keys: [(key: ActionKey, step: Int)] = []
        var result = ""
        var elapsed: TimeInterval = 0
    }

    private struct Step {
        var turn: Int
        var file: String
        var place: String
        var thinking: String?
        var lines: [String] = []
        var began = Date()
    }

    let log: PilotSessionLog
    private(set) var requests: [Request] = []
    /// What each model has used so far, by its ID.
    private(set) var spend: [String: PilotSpend] = [:]
    private var isOpen = false
    private var step: Step?
    private var stepCount = 0
    private var savedPrompt = false

    init(log: PilotSessionLog) {
        self.log = log
        log.top(PilotSpendTable.text([:]))
    }

    // MARK: Requests

    /// `task` is the whole text the model gets, when it's more than the words themselves.
    func begin(_ words: String, source: String, task: String, isAnswer: Bool, now: Date = Date()) {
        if isOpen { end("replaced by the next request", now: now) }
        var request = Request(number: requests.count + 1, words: words, began: now)
        request.isAnswer = isAnswer
        request.similarTo = isAnswer ? nil : requests.last(where: {
            now.timeIntervalSince($0.began) < 90 && Self.soundsLike(words, $0.words)
        })?.number
        requests.append(request)
        isOpen = true
        log.write("\n━━ Request \(request.number) (\(source)): \(words)", timestamp: false)
        if isAnswer { log.write("Taken as the answer to Skyfall's question.") }
        if let similar = request.similarTo { log.write("Sounds like request \(similar) again: you may be repeating yourself.") }
        if task != words { log.write("Task given to the model:\n" + task) }
    }

    /// Something said while Pilot was already working.
    func added(_ words: String, source: String) {
        update { $0.added += 1 }
        note("You added (\(source)): \(words)")
    }

    func end(_ result: String, now: Date = Date()) {
        guard isOpen else { return }
        closeStep(cutOff: true, timing: nil)
        isOpen = false
        requests[requests.count - 1].result = result
        requests[requests.count - 1].elapsed = now.timeIntervalSince(requests[requests.count - 1].began)
        log.write(Self.summary(requests[requests.count - 1]))
    }

    /// Closes anything still open and writes the table of requests.
    func finishSession(reason: String) {
        end("cut off: \(reason)")
        guard !requests.isEmpty else { return }
        var rows = ["\n━━ All requests"]
        for request in requests {
            var flags: [String] = []
            if request.added > 0 { flags.append("you added \(request.added)") }
            if request.isAnswer { flags.append("answered a question") }
            if let similar = request.similarTo { flags.append("like #\(similar)") }
            if request.repeated > 0 { flags.append("\(request.repeated) repeated") }
            if request.failed > 0 { flags.append("\(request.failed) failed") }
            rows.append("#\(request.number)  \(Self.seconds(request.elapsed))  \(request.steps) steps  \(request.words)  → \(request.result)"
                + (flags.isEmpty ? "" : "  [" + flags.joined(separator: ", ") + "]"))
        }
        let look = requests.reduce(0) { $0 + $1.lookMs }, model = requests.reduce(0) { $0 + $1.modelMs }, act = requests.reduce(0) { $0 + $1.actMs }
        rows.append("Time: looking \(Self.seconds(ms: look)) · model \(Self.seconds(ms: model)) · acting \(Self.seconds(ms: act))")
        rows.append(PilotSpendTable.text(spend))
        log.write(rows.joined(separator: "\n"), timestamp: false)
    }

    // MARK: Steps

    func beginStep(_ turn: Int, scene: PilotScene, frame: PilotEncodedFrame) {
        closeStep(cutOff: true, timing: nil)
        stepCount += 1
        let file = String(format: "step-%03d", stepCount)
        let listed = scene.prioritized(limit: scene.promptLimit)
        var place = scene.appName + (scene.windowTitle.map { " — “\(PilotScene.oneLine($0, limit: 70))”" } ?? "")
        if !scene.elements.isEmpty { place += " · \(scene.elements.count) controls" }
        let left = scene.elements.count - listed.count
        if left > 0 { place += " (\(left) NOT sent)" }
        step = Step(turn: turn, file: file, place: place)
        log.detail("Step \(turn): \(place) · \(file)")
        if !frame.jpeg.isEmpty { log.saveFile(file + ".jpg", frame.jpeg) }
        if left > 0 {
            let ids = Set(listed.map(\.id))
            var rest = scene
            rest.elements = scene.elements.filter { !ids.contains($0.id) }
            log.appendFile(file + ".txt", "CONTROLS THE MODEL WAS NOT SENT\n" + rest.promptLines(frame: frame, limit: Int.max) + "\n")
        }
    }

    /// Exactly what the model was sent for this step.
    func input(system: String, text: String, thinking: String) {
        if !savedPrompt {
            savedPrompt = true
            log.appendFile("system-prompt.txt", system)
        }
        guard let file = step?.file else { return }
        step?.thinking = thinking
        log.appendFile(file + ".txt", "SENT TO THE MODEL (thinking: \(thinking))\n" + text)
    }

    func action(_ text: String, result: PilotCommandResult, key: ActionKey?) {
        var line = (result.succeeded ? "✓ " : "✗ ") + text
        let why = [result.detail, result.evidence].compactMap { $0 }.joined(separator: "; ")
        if !why.isEmpty { line += " — " + why }
        if !result.succeeded { update { $0.failed += 1 } }
        if case .wait = result.command { update { $0.waitMs += result.milliseconds } }
        if let key, isOpen {
            if let earlier = requests[requests.count - 1].keys.last(where: { key.isRepeat(of: $0.key) }) {
                update { $0.repeated += 1 }
                line += "  ⟲ " + (earlier.step == 0 ? "done before" : "already done in step \(earlier.step)")
            }
            update { [turn = step?.turn ?? 0] in $0.keys.append((key, turn)) }
        }
        line += " (\(Self.seconds(ms: result.milliseconds)))"
        note(line)
    }

    /// A line for the short log. Inside a step it waits for the step's heading.
    func note(_ text: String) {
        if step != nil {
            log.detail(text)
            step?.lines.append(text)
        } else {
            log.write(text)
        }
    }

    func usage(_ usage: TokenUsage, model: String) {
        spend[model, default: PilotSpend()].add(usage, model: model)
        log.top(PilotSpendTable.text(spend))
        var one = PilotSpend()
        one.add(usage, model: model)
        // Jev's tokens are counted in the table and the cost, not mixed in with the model's own.
        let isModel = !model.hasPrefix("jev")
        update { request in
            request.dollars = request.dollars.flatMap { sum in one.dollars.map { sum + $0 } }
            guard isModel else { return }
            request.newTokens += one.input
            request.writtenTokens += one.written
            request.cachedTokens += one.read
            request.outputTokens += one.output
        }
    }

    func timing(_ timing: PilotTurnTiming) {
        update {
            $0.steps += timing.turn > 0 ? 1 : 0
            $0.lookMs += timing.observeMs
            $0.modelMs += timing.modelMs
            $0.thinkingMs += timing.thinkingMs ?? 0
            $0.actMs += timing.executeMs
        }
        log.detail("timing " + timing.summary)
        closeStep(cutOff: false, timing: timing)
    }

    private func closeStep(cutOff: Bool, timing: PilotTurnTiming?) {
        guard let step else { return }
        self.step = nil
        var heading = "Step \(step.turn) · \(step.place)"
        if let timing {
            heading += " · look \(Self.seconds(ms: timing.observeMs)) · model \(Self.seconds(ms: timing.modelMs))"
            if let thinking = timing.thinkingMs, thinking > 0 { heading += " (thinking \(Self.seconds(ms: thinking)))" }
            heading += " · act \(Self.seconds(ms: timing.executeMs))"
        }
        if let thinking = step.thinking { heading += " · thinking \(thinking)" }
        heading += " · \(step.file)"
        if cutOff {
            update { $0.steps += 1 }
            heading += " · CUT OFF after \(Self.seconds(Date().timeIntervalSince(step.began)))"
        }
        log.writeShort(([heading] + step.lines.map { "    " + $0 }).joined(separator: "\n"))
        if cutOff { log.detail(heading) }
    }

    private func update(_ change: (inout Request) -> Void) {
        guard isOpen, !requests.isEmpty else { return }
        change(&requests[requests.count - 1])
    }

    // MARK: Text

    static func summary(_ request: Request) -> String {
        var parts = ["Result: \(request.result)", seconds(request.elapsed), "\(request.steps) steps",
                     "look \(seconds(ms: request.lookMs))", "model \(seconds(ms: request.modelMs))", "act \(seconds(ms: request.actMs))"]
        if request.waitMs > 0 { parts.append("of which waiting \(seconds(ms: request.waitMs))") }
        if request.repeated > 0 { parts.append("\(request.repeated) repeated actions") }
        if request.failed > 0 { parts.append("\(request.failed) failed") }
        if request.added > 0 { parts.append("you added \(request.added)") }
        if request.outputTokens > 0 { parts.append("tokens \(request.newTokens) new + \(request.writtenTokens) written to cache + \(request.cachedTokens) read from cache in, \(request.outputTokens) out") }
        if let dollars = request.dollars, dollars > 0 { parts.append(String(format: "about $%.4f", dollars)) }
        return parts.joined(separator: " · ")
    }

    /// Most of the meaningful words are the same, so it's probably the same request again.
    static func soundsLike(_ a: String, _ b: String) -> Bool {
        let first = Set(PilotEchoFilter.words(a)).subtracting(PilotEchoFilter.ignoredWords)
        let second = Set(PilotEchoFilter.words(b)).subtracting(PilotEchoFilter.ignoredWords)
        guard !first.isEmpty, !second.isEmpty else { return false }
        // Against the longer of the two: "go" after a long request that says "go on" is no repeat of it.
        return Double(first.intersection(second).count) / Double(max(first.count, second.count)) >= 0.6
    }

    static func seconds(_ value: TimeInterval) -> String { String(format: "%.1f s", value) }
    static func seconds(ms: Int) -> String { String(format: "%.2f s", Double(ms) / 1000) }

    /// An action in words, with the name of what it was aimed at: `@23` means something else on
    /// every step.
    static func describe(_ command: PilotCommand, scene: PilotScene, frame: PilotEncodedFrame) -> (text: String, key: ActionKey?) {
        func name(_ target: PilotTarget) -> String {
            guard case .element(let id) = target else { return "" }
            guard let element = scene.element(id) else { return " (@\(id) isn't in the list)" }
            let p = frame.imagePoint(fromScreenPoint: element.center)
            return " = \(element.shortRole) “\(PilotScene.oneLine(element.label, limit: 60))” (\(Int(p.x)),\(Int(p.y)))"
        }
        func point(_ target: PilotTarget) -> CGPoint {
            switch target {
            case .point(let p): return p
            case .element(let id): return scene.element(id).map { frame.imagePoint(fromScreenPoint: $0.center) } ?? .zero
            }
        }
        func label(_ target: PilotTarget) -> String {
            if case .element(let id) = target { return scene.element(id)?.label ?? "" }
            return ""
        }
        switch command {
        case .click(let target, let button, let count):
            guard let target else { return (command.summary, nil) }
            return (command.summary + name(target), ActionKey(kind: "click \(button.rawValue) \(count) \(label(target))", points: [point(target)]))
        case .drag(let from, let to, let via):
            return (command.summary + name(from), ActionKey(kind: "drag", points: [point(from)] + via.map(point) + [point(to)]))
        case .type(let text, let into), .paste(let text, let into):
            return (command.summary + (into.map(name) ?? ""), ActionKey(kind: "type " + text))
        case .open(let app): return (command.summary, ActionKey(kind: "open " + app.lowercased()))
        case .openURL(let address, _): return (command.summary, ActionKey(kind: "url " + address.lowercased()))
        default: return (command.summary, nil)
        }
    }
}
