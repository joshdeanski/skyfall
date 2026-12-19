import AppKit
import AVFoundation
import Foundation
import Speech

// MARK: - Is anyone talking?

/// Finds where someone starts and stops talking in the mic's sound, from how loud it is compared
/// with the room. Only what it lets through is ever turned into words, so a quiet room can't
/// become a request, and a phrase ends on real silence instead of on a guess from its words.
struct PilotSpeechGate {
    enum Event: Equatable {
        /// Someone started talking. Holds the sound from just before, so the first word is whole.
        case began([Float])
        case sound([Float])
        /// It has just gone quiet. Perhaps that was all: what was said can already be looked at.
        case hushed
        /// No, they went on.
        case resumed
        /// They stopped. `voice` is how long they actually made sound for.
        case ended(voice: TimeInterval)
    }

    static let sampleRate = 16_000
    private static let frame = 320
    private static let frameSeconds = Double(frame) / Double(sampleRate)

    /// How much silence ends a phrase.
    var pause: TimeInterval = 0.7
    /// When set, the user decides: a phrase lasts exactly as long as the key is held.
    var held: Bool?

    private(set) var isOpen = false
    private var waiting: [Float] = []
    private var before: [Float] = []
    private var powers: [Float] = []
    private var levels: [Float] = []
    private var recent: [Bool] = []
    private var floorAtStart: Float = 0
    private var open = 0
    private var voiced = 0
    private var quiet = 0
    private var isHushed = false
    /// Between words it's rarely quiet for this long.
    private static let hush = 0.16

    /// Quieter than this is silence whatever the room sounds like.
    private static let silence: Float = -60
    private static let keptBefore = sampleRate * 3 / 5
    /// After this long without a pause, "talking" is probably a noise that started and stayed.
    private static let longPhrase = 10.0
    /// Nothing anyone says to Pilot takes longer; a video playing does.
    private static let longestPhrase = 30.0

    mutating func hear(_ samples: [Float]) -> [Event] {
        waiting += samples
        var events: [Event] = []
        var through: [Float] = []
        while waiting.count >= Self.frame {
            let piece = Array(waiting.prefix(Self.frame))
            waiting.removeFirst(Self.frame)
            // Over 60 ms, so a room's own flicker evens out.
            powers.append(Self.power(piece))
            if powers.count > 3 { powers.removeFirst() }
            let level = Self.decibels(powers.reduce(0, +) / Float(powers.count))
            levels.append(level)
            if levels.count > 250 { levels.removeFirst() }

            if isOpen {
                through += piece
                open += 1
                let length = Double(open) * Self.frameSeconds
                let floor = length > Self.longPhrase ? background : min(background, floorAtStart)
                if level > floor + 6 { voiced += 1; quiet = 0 } else { quiet += 1 }
                if held == nil, isHushed != (Double(quiet) * Self.frameSeconds >= Self.hush) {
                    isHushed.toggle()
                    events.append(.sound(through))
                    through = []
                    events.append(isHushed ? .hushed : .resumed)
                }
                let over = length >= Self.longestPhrase || (held.map { !$0 } ?? (Double(quiet) * Self.frameSeconds >= pause))
                if over {
                    events.append(.sound(through))
                    through = []
                    events.append(close())
                }
            } else {
                before += piece
                if before.count > Self.keptBefore { before.removeFirst(before.count - Self.keptBefore) }
                recent.append(level > background + 6)
                if recent.count > 9 { recent.removeFirst() }
                // A seventh of a second of sound: the shortest word is longer, a key press isn't.
                let talking = levels.count >= 25 && recent.filter { $0 }.count >= 7
                if held ?? talking {
                    isOpen = true
                    floorAtStart = background
                    open = 0
                    quiet = 0
                    isHushed = false
                    voiced = recent.filter { $0 }.count
                    events.append(.began(before))
                    before = []
                }
            }
        }
        if !through.isEmpty { events.append(.sound(through)) }
        return events
    }

    private mutating func close() -> Event {
        isOpen = false
        recent = []
        before = []
        return .ended(voice: Double(voiced) * Self.frameSeconds)
    }

    /// How loud the room is when nobody talks: the quiet end of the last five seconds. People
    /// pause between words, so it holds up while they talk.
    private var background: Float {
        guard levels.count >= 10 else { return Self.silence }
        return max(Self.silence, levels.sorted()[levels.count / 10])
    }

    private static func power(_ samples: [Float]) -> Float {
        samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))
    }

    private static func decibels(_ power: Float) -> Float { 10 * log10(max(power, 1e-12)) }
}

/// Carries sound from the audio thread, through the gate, to whoever is listening.
final class PilotSoundInbox: @unchecked Sendable {
    let events: AsyncStream<PilotSpeechGate.Event>
    private let sender: AsyncStream<PilotSpeechGate.Event>.Continuation
    private let lock = NSLock()
    private var gate: PilotSpeechGate

    init(pause: TimeInterval, held: Bool? = nil) {
        gate = PilotSpeechGate()
        gate.pause = pause
        gate.held = held
        (events, sender) = AsyncStream.makeStream(of: PilotSpeechGate.Event.self)
    }

    func hear(_ samples: [Float]) {
        lock.withLock { gate.hear(samples).forEach { sender.yield($0) } }
    }

    func hold(_ down: Bool) { lock.withLock { gate.held = down } }
    func close() { sender.finish() }
}

// MARK: - Has the sentence ended?

/// What was said, and what it's for.
struct PilotHeard: Equatable, Sendable {
    enum Use: String, Sendable {
        /// Something for Skyfall to do, or nothing at all: that's found out with a look at the screen.
        case request = "a request"
        case words = "words to type", newLine = "a new line", edit = "a change to the text"
        /// About Skyfall or the typing itself: not to be typed, and there's nothing to do.
        case aside = "said to Skyfall, nothing to do"
    }

    /// How sure it is that the sentence is complete as it stands, from 0 to 1.
    var finished: Double
    var use = Use.request
    /// The field that had the keyboard, when there was one.
    var field: PilotField?
    /// Whether it goes on with the job before it. nil when it isn't known.
    var goesOn: Bool?
    /// It's the rest of the sentence before the cursor, which a pause cut in two.
    var continues = false
    /// It asks for something to be sent, posted or paid for.
    var sends = false
    /// The other speech engine's version makes more sense.
    var otherIsRight = false
    /// It asks for Pilot's own message, the one on screen, to be closed.
    var closesMessage = false
    /// Words to type, but some of them only tell Pilot to type them ("type in …"): tidied first.
    var toldHow = false
    /// How sure it is that it was said to Skyfall itself, not meant for the text.
    var toMe = 0.0
    /// It speaks to Skyfall by its name.
    var named = false
    /// The answers behind it, for the log.
    var why = ""

    /// Words that call Skyfall by its name. Said with it, nothing is typed: "Can you hear me, Skyfall?"
    /// was typed into a note (18 December 2026).
    static let names: Set<String> = ["skyfall", "sky fall"]

    /// Words that only lead up to a name: "Hey Skyfall", "OK Skyfall".
    static let greetings: Set<String> = ["hey", "hi", "hello", "ok", "okay", "so", "and", "oh", "um", "yo"]

    /// Only when the name is said to Skyfall, at the start or the end. In the middle it's talk about it:
    /// "Today I tested Skyfall all night", dictated into a note, went to Skyfall as a job (19 December 2026).
    static func names(in said: String) -> Bool {
        let plain = said.lowercased().replacingOccurrences(of: #"[^a-z ]"#, with: " ", options: .regularExpression)
        var words = plain.split(separator: " ").map(String.init)
        // "sky fall" heard as two words counts as one.
        var index = 0
        while index + 1 < words.count {
            if names.contains(words[index] + " " + words[index + 1]) { words.replaceSubrange(index...index + 1, with: ["skyfall"]) }
            index += 1
        }
        guard let first = words.firstIndex(where: names.contains) else { return false }
        if words[..<first].allSatisfy(greetings.contains) { return true }
        return words.last.map(names.contains) ?? false
    }

    /// While dictating, what's said is for the text unless it plainly isn't: Skyfall's name, a short
    /// "send it", or clearly asking Skyfall itself. A request to someone else that was dictated into a
    /// chat box was taken as a job for Skyfall, and it replaced what had been written (18 December 2026).
    func whileDictating(words: Int) -> Use {
        guard use == .request, field != nil else { return use }
        if named || toMe >= 0.9 || sends && words <= 3 { return use }
        return .words
    }
}

/// Decides how long a pause may last before what was said is acted on. People stop to think in the
/// middle of a sentence, so it goes by what the words mean, not by how long the silence is.
///
/// The live words are judged while the pause is still going on, so the answer is usually there by
/// the time it's needed.
@MainActor
final class PilotSentence {
    /// Says what the words mean. nil when there's no Jev: then it goes by the last word.
    var judge: (@MainActor (_ said: String, _ orMaybe: String?) async throws -> PilotHeard)?
    var note: @MainActor (String) -> Void = { _ in }

    /// How long to wait for the rest of a sentence that breaks off, and when it could be either.
    static let forTheRest: TimeInterval = 3, whenUnsure: TimeInterval = 1
    /// The live words are judged once they've stood still for this long.
    static let stillness: Duration = .milliseconds(180)

    /// `other` is what the second engine had by then. Often it's only there at the very end.
    private var judged: (words: [String], other: [String], heard: PilotHeard)?
    private var judging: (words: [String], other: [String], task: Task<PilotHeard, Error>)?
    private var waiting: Task<Void, Never>?
    /// The phrase has ended and its final words are being judged. Live words that still trickle in
    /// are older than those, and mustn't push them aside.
    private var isFinal = false

    /// Someone started talking, or went on.
    func began() { isFinal = false }

    /// It has gone quiet, and these are the exact words so far. Judged now, the answer is there by the
    /// time the pause is long enough.
    func early(_ text: String, orMaybe other: String?) {
        guard judge != nil, !PilotUtterance.isPlainStop(text) else { return }
        isFinal = true
        waiting?.cancel()
        waiting = Task { [weak self] in _ = try? await self?.heard(text, orMaybe: other) }
    }

    /// The words so far, while someone is talking.
    func hearing(_ text: String) {
        guard judge != nil, !isFinal else { return }
        waiting?.cancel()
        let words = PilotEchoFilter.words(text)
        guard !words.isEmpty, words != judged?.words, words != judging?.words else { return }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: Self.stillness)
            if !Task.isCancelled { _ = try? await self?.heard(text) }
        }
    }

    /// What Jev makes of `text`, at once if it already knows.
    func heard(_ text: String, orMaybe other: String? = nil) async throws -> PilotHeard? {
        guard let judge else { return nil }
        let words = PilotEchoFilter.words(text)
        let otherWords = other.map(PilotEchoFilter.words) ?? []
        // Judged without knowing that the other engine heard something else, it isn't an answer yet: "Send
        // age." was typed that way, with "Send it" at hand.
        func covers(_ known: [String]) -> Bool { otherWords.isEmpty || known == otherWords }
        if let judged, Self.same(judged.words, words), covers(judged.other) { return judged.heard }
        let task: Task<PilotHeard, Error>
        if let judging, Self.same(judging.words, words), covers(judging.other) { task = judging.task } else {
            judging?.task.cancel()
            task = Task { try await judge(text, other) }
            judging = (words, otherWords, task)
        }
        // It normally takes a quarter of a second. Nobody should have to wait for it much longer.
        let late = Task {
            try? await Task.sleep(for: .milliseconds(900))
            if !Task.isCancelled { task.cancel() }
        }
        defer {
            late.cancel()
            if judging?.task == task { judging = nil }
        }
        let heard = try await task.value
        judged = (words, otherWords, heard)
        return heard
    }

    /// How much longer to listen before acting on `text`. 0: it's finished.
    func patience(for text: String, orMaybe other: String? = nil) async -> TimeInterval {
        isFinal = true
        waiting?.cancel()
        // No need to think about "stop", and no time to.
        if PilotUtterance.isPlainStop(text) { return 0 }
        // "…the logs of my current session with": however Jev hears it, a sentence doesn't end on "with".
        // Taken as done, Skyfall asked what was meant while the rest was still being said (19 December 2026).
        if let last = PilotEchoFilter.words(text).last, PilotUtterance.unfinishedEndings.contains(last) {
            note("“\(text)” ends on “\(last)”: listening for the rest.")
            return Self.forTheRest
        }
        do {
            if let heard = try await heard(text, orMaybe: other) {
                let wait = heard.finished >= PilotJev.yes ? 0 : heard.finished <= PilotJev.no ? Self.forTheRest : Self.whenUnsure
                if wait > 0 { note(String(format: "“%@” doesn't sound finished (%.2f): listening for the rest.", text, heard.finished)) }
                return wait
            }
        } catch {
            if Task.isCancelled { return 0 }
            note("Jev couldn't say whether that was all: \(error.localizedDescription)")
        }
        guard let last = PilotEchoFilter.words(text).last, PilotUtterance.unfinishedEndings.contains(last) else { return 0 }
        note("“\(text)” ends on “\(last)”: listening for the rest.")
        return Self.forTheRest
    }

    /// What was answered before no longer holds: another field has the keyboard, or Pilot did something.
    func forget() {
        isFinal = false
        waiting?.cancel()
        judging?.task.cancel()
        judged = nil
        judging = nil
    }

    /// The two speech engines rarely agree on every word. How it ends is what matters, and that
    /// nothing much was added.
    static func same(_ a: [String], _ b: [String]) -> Bool {
        a == b || (a.count >= 4 && abs(a.count - b.count) <= 1 && a.suffix(3) == b.suffix(3))
    }
}

// MARK: - Apple's speech engine

/// One phrase going through Apple's current speech engine. It gives words while they're being
/// said and never hears words in silence, which the older one does.
@MainActor
final class PilotPhrase {
    private(set) var text = ""
    /// It broke or stalled, so hearing nothing says nothing about the sound.
    private(set) var failed = false
    private let feed: AsyncStream<AnalyzerInput>.Continuation
    private let format: AVAudioFormat
    private let analyzer: SpeechAnalyzer
    private var running: Task<Void, Never>?
    private var reading: Task<Void, Never>?

    /// Words worth listening out for, such as the names of the apps on this Mac.
    init(locale: Locale, format: AVAudioFormat, names: [String], onWords: @escaping @MainActor (String) -> Void) {
        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        let (sound, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.analyzer = analyzer
        self.format = format
        self.feed = feed
        running = Task { [weak self] in
            let context = AnalysisContext()
            context.contextualStrings[.general] = names
            try? await analyzer.setContext(context)
            do { try await analyzer.start(inputSequence: sound) } catch { self?.failed = true }
        }
        reading = Task { [weak self] in
            var settled = ""
            do {
                for try await result in transcriber.results {
                    let words = String(result.text.characters)
                    if result.isFinal { settled += words }
                    guard let self else { return }
                    self.text = (settled + (result.isFinal ? "" : words)).trimmingCharacters(in: .whitespacesAndNewlines)
                    onWords(self.text)
                }
            } catch {
                self?.failed = true
            }
        }
    }

    func hear(_ samples: [Float]) {
        if let buffer = Self.buffer(samples, format) { feed.yield(AnalyzerInput(buffer: buffer)) }
    }

    /// Everything that was said, once the engine has caught up; nil if it couldn't tell.
    func finish() async -> String? {
        feed.finish()
        await running?.value
        // It normally takes a twentieth of a second. If it stalls, go with what it has.
        let late = Task { [analyzer] in
            try? await Task.sleep(for: .milliseconds(1200))
            if !Task.isCancelled {
                failed = true
                await analyzer.cancelAndFinishNow()
            }
        }
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch { failed = true }
        await reading?.value
        late.cancel()
        return text.isEmpty && failed ? nil : text
    }

    func cancel() {
        feed.finish()
        reading?.cancel()
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }

    private static func buffer(_ samples: [Float], _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let out = buffer.int16ChannelData {
            for index in samples.indices { out[0][index] = Int16(max(-1, min(1, samples[index])) * 32767) }
        } else if let out = buffer.floatChannelData {
            for index in samples.indices { out[0][index] = samples[index] }
        } else {
            return nil
        }
        return buffer
    }
}

/// The language the user talks in, as chosen in Settings. Empty is Auto: the Mac's own language for
/// Apple's engine, and whatever it hears for Parakeet, which can't be told a language.
enum PilotLanguage {
    static func choices() async -> [String] {
        let codes = Set(await DictationTranscriber.supportedLocales.compactMap { $0.language.languageCode?.identifier })
        return codes.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    static func name(_ code: String) -> String { Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code }

    /// With the Mac's own accent when it's the Mac's own language.
    static func locale(_ code: String) -> Locale {
        code.isEmpty || Locale.current.language.languageCode?.identifier == code ? .current : Locale(identifier: code)
    }

    /// How many words aren't in the language's dictionary, leaving out `names`. nil without a dictionary.
    @MainActor
    static func strangeWords(in text: String, _ code: String, names: [String]) -> Int? {
        let checker = NSSpellChecker.shared
        let wanted = locale(code).identifier
        guard let language = checker.availableLanguages.first(where: { $0 == wanted }) ?? checker.availableLanguages.first(where: { $0.split(separator: "_").first.map(String.init) == code }) else { return nil }
        let known = Set(names.flatMap(PilotEchoFilter.words))
        let whole = text as NSString
        var strange = 0, at = 0
        while at < whole.length {
            let found = checker.checkSpelling(of: text, startingAt: at, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            guard found.length > 0, found.location != NSNotFound else { break }
            if !PilotEchoFilter.words(whole.substring(with: found)).allSatisfy(known.contains) { strange += 1 }
            at = found.location + found.length
        }
        return strange
    }

    /// Whether to go with Apple's engine, which does keep to the language, over Parakeet: when
    /// Parakeet wrote more words the language doesn't have.
    @MainActor
    static func prefersApple(_ live: String, over exact: String, _ code: String, names: [String]) -> Bool {
        guard !code.isEmpty else { return false }
        let apple = PilotEchoFilter.words(live), parakeet = PilotEchoFilter.words(exact)
        guard !apple.isEmpty, apple != parakeet else { return false }
        // When both are proper words, what makes sense decides, and that takes more than a dictionary.
        guard let theirs = strangeWords(in: live, code, names: names), let ours = strangeWords(in: exact, code, names: names) else { return false }
        return theirs < ours
    }
}

/// Getting Apple's engine ready for the language. The model belongs to macOS and is shared
/// between apps; the first time, it may have to be downloaded.
enum PilotSpeechModel {
    struct Ready: @unchecked Sendable {
        var locale: Locale
        var format: AVAudioFormat
    }

    static func prepare(_ language: String = "") async throws -> Ready? {
        var found = await DictationTranscriber.supportedLocale(equivalentTo: PilotLanguage.locale(language))
        if found == nil { found = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) }
        guard let locale = found else { return nil }
        let module = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        if await AssetInventory.status(forModules: [module]) != .installed,
           let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              format.sampleRate == Double(PilotSpeechGate.sampleRate), format.channelCount == 1 else { return nil }
        return Ready(locale: locale, format: format)
    }
}
