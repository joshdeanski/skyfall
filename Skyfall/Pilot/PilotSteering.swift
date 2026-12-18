import Foundation

/// What words said while Pilot is working mean for the work in hand.
enum PilotSense: Equatable, Sendable {
    /// Something to add or do later: keep going, and work it in.
    case carryOn
    /// What's being done now is wrong or has to change: finish the action in hand, then think again.
    case rethink
    /// Drop the job. `andDo`: the words also ask for something else to be done.
    case stop(andDo: Bool)
    /// A comment that asks for nothing.
    case nothing

    var title: String {
        switch self {
        case .carryOn: "keep going and work it in"
        case .rethink: "finish this action, then rethink"
        case .stop(let more): more ? "stop, then do what was said" : "stop"
        case .nothing: "nothing to do about it"
        }
    }
}

/// The words the user adds while Pilot works, and what each means for the work in hand.
///
/// Talking never pauses Pilot by itself. The live words are judged as they come in, and only when
/// they sound like "stop" so far does the next action wait for the rest of the sentence: "close
/// this…" may still turn out to be "close this after this move".
@MainActor
final class PilotSteering {
    private struct Entry { let id = UUID(); var words: String; var sense: PilotSense? }

    /// Says what words mean. nil when there's no Jev: then everything means "rethink".
    var judge: (@MainActor (String) async throws -> PilotSense)?
    var note: @MainActor (String) -> Void = { _ in }

    /// How long a sentence that sounds like "stop" may hold the next action after its last new word.
    static let patience: TimeInterval = 2.5
    /// How long a finished sentence may hold it while it's being judged, if nothing pointed to "stop".
    static let sortingTime: TimeInterval = 0.5

    private var entries: [Entry] = []
    /// Which job the words belong to.
    private var job = 0
    private var judged: (words: [String], sense: PilotSense)?
    private var live: String?
    private var judging: Task<Void, Never>?
    private var holdUntil = Date.distantPast

    var hasWords: Bool { !entries.isEmpty }
    var mustRethink: Bool { entries.contains { $0.sense == .rethink } }

    /// Something is being said, or it isn't known yet what it means.
    var undecided: Bool { live != nil || entries.contains { $0.sense == nil } }

    /// The words so far, while the user is still talking. Empty when the sentence is over.
    func hearing(_ text: String) {
        guard let judge else { return }
        let words = PilotEchoFilter.words(text)
        guard words.count >= 2 else {
            live = nil
            if words.isEmpty { holdUntil = .distantPast }
            return
        }
        live = text
        if Date() < holdUntil { holdUntil = Date().addingTimeInterval(Self.patience) }
        guard judging == nil else { return }
        judging = Task { [weak self] in
            // Always the newest words; what was said meanwhile is skipped.
            while let self, let next = self.live, !Task.isCancelled {
                let words = PilotEchoFilter.words(next)
                if words == self.judged?.words { break }
                guard let sense = try? await judge(next) else { break }
                guard !Task.isCancelled else { return }
                self.judged = (words, sense)
                guard self.live != nil else { break }
                if case .stop = sense {
                    if Date() >= self.holdUntil { self.note("“\(next)” sounds like stop so far: the next action waits for the rest.") }
                    self.holdUntil = Date().addingTimeInterval(Self.patience)
                } else {
                    self.holdUntil = .distantPast
                }
            }
            self?.judging = nil
        }
    }

    /// A finished sentence. `then` is told what it means, at once if that's already known.
    func add(_ words: String, handOver: String? = nil, then: @escaping @MainActor (PilotSense) -> Void) {
        live = nil
        let entry = Entry(words: handOver ?? words)
        entries.append(entry)
        guard let judge else { return settle(entry.id, .rethink, then) }
        if let judged, judged.words == PilotEchoFilter.words(words) { return settle(entry.id, judged.sense, then) }
        let soundedLikeStop: Bool = { if case .stop = judged?.sense { return true }; return false }()
        holdUntil = Date().addingTimeInterval(soundedLikeStop ? Self.patience : Self.sortingTime)
        Task { [weak self, job] in
            let sense: PilotSense
            do { sense = try await judge(words) } catch {
                // Not knowing isn't the same as "carry on": take the middle road.
                self?.note("Jev couldn't sort that: \(error.localizedDescription)")
                sense = .rethink
            }
            if self?.job == job { self?.settle(entry.id, sense, then) }
        }
    }

    private func settle(_ id: UUID, _ sense: PilotSense, _ then: @MainActor (PilotSense) -> Void) {
        holdUntil = .distantPast
        judged = nil
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            // Already handed over, so only "stop" still changes anything.
            if case .stop = sense { then(sense) }
            return
        }
        switch sense {
        case .nothing, .stop: entries.remove(at: index)
        case .carryOn, .rethink: entries[index].sense = sense
        }
        then(sense)
    }

    /// Returns when the next action may go ahead: at once, unless the user seems to be saying stop.
    func clearToAct() async {
        let began = Date()
        while Date() < holdUntil, !mustRethink, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        let held = Date().timeIntervalSince(began)
        if held > 0.05 { note(String(format: "Held the next action for %.1f s to hear what you meant.", held)) }
    }

    /// Returns once it's known what everything said so far means.
    func sorted() async {
        let deadline = Date().addingTimeInterval(2)
        while entries.contains(where: { $0.sense == nil }), Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Hands over everything said since the last time.
    func take() -> [String] {
        defer { entries.removeAll() }
        return entries.map(\.words)
    }

    /// For a new job.
    func reset() {
        job += 1
        entries.removeAll()
        judging?.cancel()
        judging = nil
        judged = nil
        live = nil
        holdUntil = .distantPast
    }
}
