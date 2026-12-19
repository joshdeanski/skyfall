import AVFoundation
import Foundation
@preconcurrency import ScreenCaptureKit

/// How long the user spoke, and how long after their last word Pilot acted on it.
struct PilotSpeechTiming: Equatable, Sendable {
    var spoke: TimeInterval
    var delay: TimeInterval
}

/// Listening for Pilot. The mic runs through Skyfall's echo-cancelled audio session. Nothing is
/// turned into words until someone talks (`PilotSpeechGate`). Apple's speech engine gives the
/// words live; when the more accurate Parakeet model is on this Mac, it has the final say. Each
/// phrase is then checked against what the Mac itself is playing, so a video isn't taken as you.
@MainActor
final class PilotVoice {
    /// Called with each finished utterance that sounds like the user, not the speakers, and what
    /// the other speech engine made of it when they didn't agree.
    var onUtterance: ((String, String?) -> Void)?
    /// Called with an utterance that was dropped because the Mac was playing the same words.
    var onDiscarded: ((String) -> Void)?
    /// Live partial text while the user is talking.
    var onPartial: ((String) -> Void)?
    /// Every finished utterance before filtering, for the session log.
    var onHeard: ((String, PilotSpeechTiming?) -> Void)?
    /// Diagnostics for the session log (restarts, sounds that weren't words).
    var onDiagnostic: ((String) -> Void)?
    /// Someone has just started talking.
    var onBegan: (() -> Void)?
    /// Only one of the two engines heard words. It may have been a noise.
    var onDoubtful: ((String) -> Void)?
    /// Listening can't go on; says why.
    var onStopped: ((String) -> Void)?

    /// How much silence ends a phrase.
    var pause: TimeInterval = 0.7
    /// Whether a phrase is a whole sentence, or the rest is still to come.
    let sentence = PilotSentence()
    /// Only listen between `hold(true)` and `hold(false)`.
    var onlyWhileHeld = false
    /// The language to listen for, such as "en". Empty is Auto.
    var language = ""
    /// Words to listen out for: the names of the apps on this Mac.
    var names: [String] = []
    /// The user's own names among them, to write as they are.
    var ownNames: [String] = []

    private let session = LiveAudioSession()
    private let systemAudio = PilotSystemAudioListener()
    private var inbox: PilotSoundInbox?
    private var listening: Task<Void, Never>?
    private var preparing: Task<Void, Never>?
    private var model: PilotSpeechModel.Ready?
    private var parakeet: ParakeetTranscriber?
    private var phrase: PilotPhrase?
    private var sound: [Float] = []
    /// A phrase that ended but hasn't been passed on yet. If they go on talking before it is, it's
    /// the first part of what they say next: the whole is turned into words again, in one go.
    private var pending: (number: Int, sound: [Float], voice: TimeInterval, task: Task<Void, Never>)?
    private var phrases = 0
    /// Parakeet's words for the phrase so far, made as soon as it went quiet.
    private var early: Task<String?, Never>?
    /// What Apple's engine has made of the phrase so far.
    private var liveWords = ""
    private var voiceBefore: TimeInterval = 0
    /// More than this is never held back.
    private static let longestHeld = 40 * PilotSpeechGate.sampleRate
    private var lettingGo: Task<Void, Never>?
    private(set) var isListening = false

    var inputLevel: Double { session.inputLevel }

    /// Whether Pilot's mic uses the system's echo cancellation. Off: Pilot has its own echo filter
    /// (`PilotSystemAudio`), and turning the system's on and off held everything up for 0.6 to
    /// 2.5 s each time. `defaults write io.github.joshdeanski.skyfall PilotEchoCancellation -bool true` brings it back.
    static var usesEchoCancellation: Bool { UserDefaults.standard.bool(forKey: "PilotEchoCancellation") }

    /// Starts listening. The speech engines begin loading at once and the microphone starts off
    /// the main thread, alongside them; `failed` is told if it can't.
    func start(failed: @escaping @MainActor (String) -> Void) {
        guard !isListening else { return }
        session.onTrouble = { [weak self] what, lost in
            self?.onDiagnostic?(what)
            if lost { self?.onStopped?(what) }
        }
        session.usesVoiceProcessing = Self.usesEchoCancellation
        begin()
        if let inbox { session.listen { inbox.hear($0) } }
        PilotLagLog.step("voice: listening set up, mic and speech engines starting")
        Task { [weak self] in
            guard let self else { return }
            let error = await self.session.startInBackground()
            PilotLagLog.step(error == nil ? "voice: mic running" : "voice: mic failed")
            guard let error, self.isListening else { return }
            self.stop()
            failed(error)
        }
    }

    /// Everything but the microphone, so saved sound can be played through it in tests.
    func begin() {
        isListening = true
        let inbox = PilotSoundInbox(pause: pause, held: onlyWhileHeld ? false : nil)
        self.inbox = inbox
        listening = Task { [weak self] in
            for await event in inbox.events { self?.handle(event) }
        }
        prepare()
    }

    /// 16 kHz mono samples, as from the microphone.
    func hear(_ samples: [Float]) { inbox?.hear(samples) }

    /// The same, from any thread, as the microphone does it.
    var inlet: (@Sendable ([Float]) -> Void)? {
        guard let inbox else { return nil }
        return { inbox.hear($0) }
    }
    /// Every speech engine there is has loaded.
    var isReady: Bool { isListening && model != nil && (parakeet != nil || !ParakeetModelStore.shared.isInstalled) }
    /// Someone is talking, or what they said hasn't been passed on yet.
    var isBusy: Bool { phrase != nil || pending != nil }

    func stop() {
        guard isListening else { return }
        isListening = false
        preparing?.cancel()
        listening?.cancel()
        pending?.task.cancel()
        pending = nil
        voiceBefore = 0
        sentence.forget()
        inbox?.close()
        inbox = nil
        phrase?.cancel()
        phrase = nil
        sound = []
        PilotLagLog.step("voice: speech stopped")
        session.stopInBackground()
        PilotLagLog.step("voice: audio session stopping (background)")
        systemAudio.stop()
        PilotLagLog.step("voice: echo filter stopped")
        // Its memory is only borrowed while Pilot listens; loading it again takes under a second.
        parakeet = nil
    }

    /// The key is down (listen) or up (send what was said). People let go as they finish the
    /// last word, so it listens a moment longer.
    func hold(_ down: Bool) {
        lettingGo?.cancel()
        guard !down else { inbox?.hold(true); return }
        lettingGo = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { self?.inbox?.hold(false) }
        }
    }

    private func prepare() {
        preparing = Task { [weak self, language] in
            do {
                let model = try await PilotSpeechModel.prepare(language)
                PilotLagLog.step("voice: Apple's speech engine ready")
                guard let self, !Task.isCancelled, self.isListening else { return }
                self.model = model
                if let model {
                    self.systemAudio.start(model)
                    PilotLagLog.step("voice: echo filter started")
                } else {
                    self.onStopped?("Apple's speech engine doesn't support this language yet.")
                    return
                }
            } catch {
                guard let self, !Task.isCancelled, self.isListening else { return }
                self.onStopped?("Couldn't get speech recognition ready: \(error.localizedDescription)")
                return
            }
            guard ParakeetModelStore.shared.isInstalled else { return }
            let directory = ParakeetModelStore.shared.directory
            let loaded = await Task.detached(priority: .userInitiated) { try? await ParakeetTranscriber.load(from: directory) }.value
            guard let self, !Task.isCancelled, self.isListening else { return }
            self.parakeet = loaded
            PilotLagLog.step(loaded == nil ? "voice: Parakeet failed to load" : "voice: Parakeet loaded")
            self.onDiagnostic?(loaded == nil ? "Parakeet couldn't be loaded; using Apple's engine." : "Parakeet is ready.")
        }
    }

    private func handle(_ event: PilotSpeechGate.Event) {
        switch event {
        case .began(let before):
            sentence.began()
            onBegan?()
            early = nil
            liveWords = ""
            sound = before
            voiceBefore = 0
            if let pending, pending.sound.count < Self.longestHeld {
                pending.task.cancel()
                sound = pending.sound + before
                voiceBefore = pending.voice
                self.pending = nil
            }
            listenLive(to: sound)
        case .sound(let more):
            sound += more
            // It wasn't ready yet when this phrase began: catch up.
            if phrase == nil { listenLive(to: sound) } else { phrase?.hear(more) }
        case .hushed:
            guard let parakeet, sound.count < Self.longestHeld, early == nil else { return }
            // A little silence after it, or the last word may be left out.
            let soFar = sound + [Float](repeating: 0, count: PilotSpeechGate.sampleRate / 4)
            let hearing = Task.detached(priority: .userInitiated) { try? parakeet.transcribe(soFar) }
            early = hearing
            Task { [weak self] in
                guard let exact = await hearing.value, let self, self.early == hearing, let heard = self.read(live: self.liveWords, better: exact, aloud: false) else { return }
                self.sentence.early(heard.words, orMaybe: heard.other)
            }
        case .resumed:
            early = nil
            sentence.began()
        case .ended(let voice):
            let phrase = phrase, sound = sound, parakeet = parakeet, early = early, earlier = pending?.task, spoke = voice + voiceBefore
            let ended = Date(), pause = onlyWhileHeld ? 0 : pause, waits = !onlyWhileHeld && sound.count < Self.longestHeld
            self.phrase = nil
            self.sound = []
            phrases += 1
            pending = (phrases, sound, spoke, Task { [weak self, number = phrases] in
                let exact = early ?? parakeet.map { engine in Task.detached(priority: .userInitiated) { try? engine.transcribe(sound) } }
                let live = await phrase?.finish()
                let better = await exact?.value ?? nil
                await earlier?.value
                guard let self, !Task.isCancelled, self.isListening else { return }
                let heard = self.read(live: live, better: better)
                if let heard, waits {
                    let patience = await self.sentence.patience(for: heard.words, orMaybe: heard.other)
                    if patience > 0 { try? await Task.sleep(for: .seconds(patience)) }
                }
                // They went on talking: this is now part of what comes next.
                guard !Task.isCancelled, self.isListening else { return }
                if self.pending?.number == number { self.pending = nil }
                if self.phrase == nil { self.onPartial?("") }
                if let heard { self.deliver(heard.words, or: heard.other, PilotSpeechTiming(spoke: spoke, delay: pause + Date().timeIntervalSince(ended))) }
            })
        }
    }

    /// The words to go with, and the other engine's if it heard something else. nil for a noise.
    private func read(live: String?, better: String?, aloud: Bool = true) -> (words: String, other: String?)? {
        let onDiagnostic = aloud ? onDiagnostic : nil
        guard var words = Self.agreed(live: live, exact: better) else {
            if aloud, live != nil, better != nil, let only = [live, better].compactMap({ $0 }).first(where: { PilotEchoFilter.words($0).count >= 2 }) { onDoubtful?(only) }
            if live == nil, better == nil {
                onDiagnostic?("Neither speech engine could take in what was said.")
            } else if live?.isEmpty == false || better?.isEmpty == false {
                onDiagnostic?("A noise, not words (Apple heard “\(live ?? "?")”, Parakeet “\(better ?? "?")”).")
            }
            return nil
        }
        if let better, let live, PilotEchoFilter.words(better) != PilotEchoFilter.words(live) { onDiagnostic?("Apple heard “\(live)”, Parakeet “\(better)”.") }
        var other = Self.otherHearing(live: live, exact: better)
        if let live, let better, PilotLanguage.prefersApple(live, over: better, language, names: names) {
            onDiagnostic?("Went with Apple's, for \(PilotLanguage.name(language)).")
            words = live
            other = better
        }
        let written = PilotNames.corrected(Self.writingAddresses(in: words, heardAs: live), ownNames)
        return (written.text, written.other ?? other)
    }

    private func listenLive(to sound: [Float]) {
        guard let model else { return }
        phrase = PilotPhrase(locale: model.locale, format: model.format, names: names) { [weak self] in
            self?.liveWords = $0
            self?.sentence.hearing($0)
            self?.onPartial?($0)
        }
        phrase?.hear(sound)
    }

    /// The words to go with. Either engine can hear a word in a breath or a bump, but hardly ever
    /// both, so with two of them both must have heard something. nil is an engine that isn't there
    /// or broke: the other then decides alone, so one failing never leaves Pilot deaf.
    static func agreed(live: String?, exact: String?) -> String? {
        guard let live else { return exact?.isEmpty == false ? exact : nil }
        guard let exact else { return live.isEmpty ? nil : live }
        return live.isEmpty || exact.isEmpty ? nil : exact
    }

    /// Parakeet writes an address as it's said, "example dot com". Apple's engine writes
    /// "example.com", so where it heard that same address, use its spelling.
    static func writingAddresses(in words: String, heardAs live: String?) -> String {
        guard let live = live?.lowercased() else { return words }
        return words.replacing(/[A-Za-z0-9-]+(?:\s+dot\s+[A-Za-z0-9-]+)+/.ignoresCase()) { match in
            let address = String(match.output.replacing(/\s+dot\s+/.ignoresCase(), with: "."))
            return live.contains(address.lowercased()) ? address : String(match.output)
        }
    }

    /// What Apple's engine heard, if it's really something else than what Parakeet did.
    static func otherHearing(live: String?, exact: String?) -> String? {
        guard let live, let exact else { return nil }
        func plain(_ text: String) -> String { PilotEchoFilter.words(text).filter { !["uh", "um", "dot"].contains($0) }.joined() }
        return plain(live).isEmpty || plain(live) == plain(exact) ? nil : live
    }

    /// The words Skyfall itself was saying out loud at a moment or since (a reply read out). Its own
    /// sound is left out of what the Mac is heard playing, so it's told here instead.
    var ownSpeech: ((Date) -> [String])?

    /// Whether words are only what the Mac itself is playing, or Skyfall saying a reply, for words
    /// that began to be heard at `began`.
    func isEcho(_ words: String, began: Date = Date()) -> Bool {
        if PilotEchoFilter.isEcho(words, recentSystemSpeech: systemAudio.recentWords(within: 15)) { return true }
        let own = ownSpeech?(began) ?? []
        return !own.isEmpty && PilotEchoFilter.repeats(words, of: own)
    }

    private func deliver(_ words: String, or other: String?, _ timing: PilotSpeechTiming) {
        onHeard?(words, timing)
        if isEcho(words, began: Date().addingTimeInterval(-(timing.delay + timing.spoke))) {
            onDiscarded?(words)
        } else {
            onUtterance?(words, other)
        }
    }
}

// MARK: - Echo filter

enum PilotEchoFilter {
    static let ignoredWords: Set<String> = ["the", "a", "an", "and", "to", "of", "it", "is", "in", "on", "i", "you", "that", "this", "for", "with", "uh", "um"]

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Whether what the mic heard is Skyfall's own reply coming back: its words in the reply's own
    /// order. Sharing words isn't enough: "It is there", said while a reply about where an app is was
    /// read out, was thrown away as an echo (19 December 2026). Up to four words have to come in a row
    /// as they were said; longer, three quarters of them in order.
    static func repeats(_ utterance: String, of said: [String]) -> Bool {
        let heard = words(utterance)
        guard !heard.isEmpty, !said.isEmpty else { return false }
        if heard.count <= 4 {
            guard heard.count <= said.count else { return false }
            return (0...(said.count - heard.count)).contains { Array(said[$0..<$0 + heard.count]) == heard }
        }
        var previous = [Int](repeating: 0, count: said.count + 1)
        for word in heard {
            var current = [Int](repeating: 0, count: said.count + 1)
            for (index, theirs) in said.enumerated() {
                current[index + 1] = theirs == word ? previous[index] + 1 : max(previous[index + 1], current[index])
            }
            previous = current
        }
        return Double(previous[said.count]) >= 0.75 * Double(heard.count)
    }

    /// True when most of what the mic heard was also just played by the Mac.
    static func isEcho(_ utterance: String, recentSystemSpeech: [String]) -> Bool {
        guard !recentSystemSpeech.isEmpty else { return false }
        let system = Set(recentSystemSpeech)
        let heard = words(utterance)
        let content = heard.filter { !ignoredWords.contains($0) }
        let considered = content.isEmpty ? heard : content
        guard !considered.isEmpty else { return false }
        let matched = considered.filter { system.contains($0) }.count
        if considered.count <= 2 { return matched == considered.count }
        return Double(matched) / Double(considered.count) >= 0.6
    }
}

// MARK: - Intent of an utterance

enum PilotUtterance {
    enum Kind: Equatable {
        /// "stop", "wait", "hold on" — halt now. Any words after it become the next instruction.
        case stop(rest: String?)
        /// Throwaway sounds and fillers ("yeah", "um", "now").
        case filler
        case instruction(String)
    }

    static let stopPhrases = ["stop", "wait", "hold on", "hang on", "pause", "cancel", "no no", "nope", "never mind", "nevermind", "forget it", "can you wait", "just wait", "stop that"]
    /// Words that hardly ever end a sentence. "On", "in", "that" and "this" often do: "turn it on".
    static let unfinishedEndings: Set<String> = [
        "to", "the", "a", "an", "and", "or", "of", "for", "with", "at", "from", "into", "my", "your", "called", "named", "but",
        "about", "because", "if", "than"
    ]

    static let fillers: Set<String> = [
        "yeah", "yep", "yes", "ok", "okay", "um", "uh", "hmm", "mm", "now", "so", "see", "right", "and", "but",
        "like", "well", "oh", "ah", "huh", "cool", "nice", "alright", "all right", "thanks", "thank you", "finally", "actually"
    ]

    /// Said to someone else in the room, not to Pilot.
    static let interjections: Set<String> = [
        "yo", "hey", "hi", "hello", "bro", "dude", "man", "mate", "wow", "whoa", "damn", "shit", "oh shit", "oh my god", "jesus", "lol", "haha"
    ]

    static func isInterjection(_ raw: String) -> Bool {
        interjections.contains(raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)))
    }

    /// "Pause", "stop the video", "pause it": things to do to what's playing, when Pilot itself
    /// has nothing to stop.
    static func isMediaCommand(_ raw: String) -> Bool {
        let words = PilotEchoFilter.words(raw.lowercased())
        guard let first = words.first else { return false }
        return ["pause", "stop", "play", "mute", "unmute", "resume"].contains(first) && words.count <= 5
    }

    /// Only "stop" in some form, with nothing to stop named ("stop the video" names something).
    static func isBareStop(_ raw: String) -> Bool {
        let words = PilotEchoFilter.words(raw)
        return words.contains("stop") && words.allSatisfy { ["stop", "it", "that", "ok", "okay", "just", "please", "now"].contains($0) }
    }

    /// Nothing but "stop" in some form: no need to think about what it means.
    static func isPlainStop(_ raw: String) -> Bool {
        guard classify(raw) == .stop(rest: nil) else { return false }
        let plain: Set<String> = ["stop", "wait", "hold", "hang", "on", "pause", "cancel", "never", "nevermind", "mind", "forget", "no", "nope",
                                  "it", "that", "ok", "okay", "just", "please", "now", "yeah", "can", "you"]
        return PilotEchoFilter.words(raw).allSatisfy(plain.contains)
    }

    /// "Stop dictation", "turn the dictation off please": getting out of it must always work, even
    /// when there's nobody to ask what was meant.
    static func endsDictation(_ raw: String) -> Bool {
        let words = PilotEchoFilter.words(raw), thing: Set<String> = ["dictation", "dictating"]
        let ending: Set<String> = ["stop", "end", "exit", "quit", "leave", "finish", "finished", "cancel", "close", "off", "out", "done", "over", "disable", "deactivate"]
        let around: Set<String> = ["the", "this", "that", "mode", "please", "now", "ok", "okay", "can", "you", "turn", "switch", "get", "of", "with", "is", "i'm", "im", "i", "m", "am", "skyfall", "pilot", "just"]
        return words.contains(where: thing.contains) && words.contains(where: ending.contains) && words.allSatisfy { thing.contains($0) || ending.contains($0) || around.contains($0) }
            && !saysNotToStop(raw.lowercased())
    }

    /// "Don't stop", "keep going and never stop": the opposite of stop.
    static func saysNotToStop(_ lower: String) -> Bool {
        let text = lower.replacingOccurrences(of: "’", with: "'")
        return text.firstMatch(of: /\b(?:don'?t|do not|never(?! ?mind)|not|without)\s+(?:\w+\s+)?(?:stop|stopping|pause|pausing|wait|waiting|cancel|quit)\b/) != nil
    }

    /// Words that can come before a stop without changing it: "Just stop for a second" went on as a
    /// request while the job carried on (19 December 2026).
    static let leadIns: Set<String> = ["just", "ok", "okay", "hey", "skyfall", "please", "um", "uh", "so", "oh", "alright", "right", "actually", "sorry", "yeah"]

    static func classify(_ raw: String) -> Kind {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if saysNotToStop(text.lowercased()) { return .instruction(text) }
        // Words before a stop phrase that say nothing of their own.
        var stripped = text
        while let first = stripped.split(whereSeparator: { $0 == " " || $0 == "," }).first, leadIns.contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
            stripped = String(stripped.dropFirst(first.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        }
        if stopPhrases.contains(where: { stripped.lowercased() == $0 || stripped.lowercased().hasPrefix($0 + " ") || stripped.lowercased().hasPrefix($0 + ",") }) { text = stripped }
        let lower = text.lowercased()
        for phrase in stopPhrases {
            if lower == phrase || lower.hasPrefix(phrase + " ") || lower.hasPrefix(phrase + ",") {
                var rest = String(text.dropFirst(phrase.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                for lead in ["stop", "wait", "please", "that", "just", "for a second", "for a sec", "for a moment", "for a minute", "a second", "a sec"] where rest.lowercased().hasPrefix(lead + " ") || rest.lowercased() == lead || rest.lowercased().hasPrefix(lead + ".") || rest.lowercased().hasPrefix(lead + ",") {
                    rest = String(rest.dropFirst(lead.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                }
                // "Stop playing this" is just a stop; "wait, go back to the start" also gives a new instruction.
                let restWords = PilotEchoFilter.words(rest)
                let isNewInstruction = restWords.count >= 3 && !(restWords.first?.hasSuffix("ing") ?? false)
                    && !["it", "this", "that", "now"].contains(restWords.first ?? "")
                    && !restWords.contains("stop")
                return .stop(rest: isNewInstruction ? rest : nil)
            }
        }
        // "never mind, just stop" / "ok stop that": a stop word inside a short phrase.
        let shortWords = PilotEchoFilter.words(lower)
        let asking = ["why", "what", "when", "did", "how", "where", "who", "does"].contains(shortWords.first ?? "")
        if !asking, shortWords.count <= 6, shortWords.contains("stop") || lower.contains("never mind") || lower.contains("hold on") {
            return .stop(rest: nil)
        }
        if lower.isEmpty || fillers.contains(lower) { return .filler }
        let words = PilotEchoFilter.words(lower)
        if words.allSatisfy({ fillers.contains($0) }) { return .filler }
        return .instruction(text)
    }
}

// MARK: - What the Mac is playing

/// Turns the Mac's own audio output (not the mic) into words, so the echo filter knows what the
/// speakers just said. Uses ScreenCaptureKit audio capture, which needs Screen Recording.
@MainActor
final class PilotSystemAudioListener {
    private var stream: SCStream?
    private var tap: PilotSystemAudioTap?
    private var listening: Task<Void, Never>?
    private var phrase: PilotPhrase?
    private var heard: [(word: String, at: Date)] = []
    private var counted = 0

    func start(_ model: PilotSpeechModel.Ready) {
        guard listening == nil, PilotScreenCapture.hasPermission() else { return }
        let inbox = PilotSoundInbox(pause: 0.7)
        let tap = PilotSystemAudioTap(inbox: inbox)
        self.tap = tap
        listening = Task { [weak self] in
            guard let stream = try? await Self.open(tap), let self, !Task.isCancelled else { return }
            self.stream = stream
            for await event in inbox.events { self.handle(event, model) }
        }
    }

    func stop() {
        listening?.cancel()
        listening = nil
        phrase?.cancel()
        phrase = nil
        heard = []
        tap?.inbox.close()
        tap = nil
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
    }

    func recentWords(within seconds: TimeInterval) -> [String] {
        let cutoff = Date().addingTimeInterval(-seconds)
        heard.removeAll { $0.at < cutoff.addingTimeInterval(-30) }
        return heard.filter { $0.at >= cutoff }.map(\.word)
    }

    private func handle(_ event: PilotSpeechGate.Event, _ model: PilotSpeechModel.Ready) {
        switch event {
        case .hushed, .resumed: break
        case .began(let before):
            counted = 0
            phrase = PilotPhrase(locale: model.locale, format: model.format, names: []) { [weak self] text in
                guard let self else { return }
                let words = PilotEchoFilter.words(text)
                guard words.count > self.counted else { return }
                let now = Date()
                self.heard.append(contentsOf: words[self.counted...].map { ($0, now) })
                self.counted = words.count
            }
            phrase?.hear(before)
        case .sound(let more):
            phrase?.hear(more)
        case .ended:
            let finished = phrase
            phrase = nil
            Task { _ = await finished?.finish() }
        }
    }

    private static func open(_ tap: PilotSystemAudioTap) async throws -> SCStream? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = PilotSpeechGate.sampleRate
        configuration.channelCount = 1
        // Video is required by the API; keep it tiny and slow.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: nil)
        try stream.addStreamOutput(tap, type: .audio, sampleHandlerQueue: DispatchQueue(label: "skyfall.systemaudio", qos: .utility))
        try await stream.startCapture()
        return stream
    }
}

private final class PilotSystemAudioTap: NSObject, SCStreamOutput {
    let inbox: PilotSoundInbox

    init(inbox: PilotSoundInbox) { self.inbox = inbox }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        // 16 kHz mono 32-bit floats, as asked for above.
        try? sampleBuffer.withAudioBufferList { list, _ in
            guard let data = list.first?.mData, let size = list.first?.mDataByteSize else { return }
            inbox.hear(Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(size) / MemoryLayout<Float>.size)))
        }
    }
}
