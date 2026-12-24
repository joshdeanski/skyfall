import AVFoundation
import Foundation
import Observation

/// Reads Skyfall's replies out loud in the voice chosen in Settings → Voice: ElevenLabs, OpenRouter,
/// or the Mac's own. When a provider can't speak (no key, no network, out of quota), the Mac's own
/// voice says it instead and `onFallback` is told why.
///
/// Nothing is kept between replies: the audio is fetched off the main thread, a player or
/// synthesizer is made for it, and both are let go once it has been said or stopped.
@MainActor
@Observable
final class SpeechSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    struct Keys: Sendable {
        var elevenLabs = ""
        var openRouter = ""
    }

    private(set) var isSpeaking = false

    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var currentUtterance: AVSpeechUtterance?
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var streamPlayer: SpeechStreamPlayer?
    @ObservationIgnored private var synthesisTask: Task<Void, Never>?
    @ObservationIgnored private var onFinish: (@MainActor (String?) -> Void)?
    @ObservationIgnored private var generation = 0
    /// The words being said, and when they stopped being heard (nil while they still are), for the
    /// echo filter: Skyfall's own sound isn't in what it hears the Mac play.
    @ObservationIgnored private var said: (words: [String], until: Date?)?

    /// How long after it stopped the room may still carry Skyfall's voice into the microphone.
    nonisolated static let echoMargin: TimeInterval = 0.6

    /// Says `text`, cutting off whatever was still being said. `onFallback` is told why the chosen
    /// provider couldn't, when the Mac's own voice says it instead; `onFinish` once it's over (an
    /// error if even that failed, nil when it was said or stopped).
    func speak(
        _ text: String,
        settings: SpeechSettings,
        keys: Keys,
        onFallback: @escaping @MainActor (String) -> Void = { _ in },
        onFinish: @escaping @MainActor (String?) -> Void = { _ in }
    ) {
        stop()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return onFinish(nil) }

        generation += 1
        let token = generation
        self.onFinish = onFinish
        isSpeaking = true
        said = (PilotEchoFilter.words(trimmed), nil)

        guard settings.provider != .system else { return speakWithMac(trimmed, settings: settings) }

        let rate = settings.provider == .openRouter ? min(max(settings.openRouterPlaybackRate, 0.5), 2.0) : 1.0
        if let schema = settings.realtime {
            return speakRealtime(trimmed, settings: settings, schema: schema, rate: rate, key: keys.openRouter, onFallback: onFallback)
        }
        synthesisTask = Task { [weak self] in
            do {
                let audio = try await TTSService.synthesize(
                    text: trimmed,
                    settings: settings,
                    elevenLabsAPIKey: keys.elevenLabs,
                    openRouterAPIKey: keys.openRouter
                )
                try Task.checkCancellation()
                let prepared = try await Self.preparePlayer(audio, rate: rate)
                guard let self, self.generation == token else { return }
                try self.play(prepared.player)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == token else { return }
                self.synthesisTask = nil
                onFallback(TTSService.friendlyMessage(for: error, provider: settings.provider))
                self.speakWithMac(trimmed, settings: settings)
            }
        }
    }

    /// Stops whatever is being said, at once, and lets go of what was saying it.
    func stop() {
        generation += 1
        synthesisTask?.cancel()
        synthesisTask = nil
        onFinish = nil
        currentUtterance = nil
        audioPlayer?.delegate = nil
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.stop()
        streamPlayer = nil
        if let synthesizer, synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        synthesizer?.delegate = nil
        synthesizer = nil
        if isSpeaking, said?.until == nil { said?.until = Date() }
        isSpeaking = false
    }

    /// The words of what Skyfall was saying out loud at `moment` or since, for the echo filter.
    /// Empty when it had already stopped by then: an answer that begins after the question has
    /// been said is the user's, even in the question's own words.
    func words(heardSince moment: Date) -> [String] {
        guard let said else { return [] }
        if let until = said.until, moment > until.addingTimeInterval(Self.echoMargin) { return [] }
        return said.words
    }

    // MARK: - The Mac's own voice

    private func speakWithMac(_ text: String, settings: SpeechSettings) {
        let utterance = AVSpeechUtterance(string: text)
        // No voice: the one chosen in System Settings → Accessibility → Spoken Content.
        let chosen = settings.systemVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: chosen) {
            utterance.voice = voice
        }
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        self.synthesizer = synthesizer
        currentUtterance = utterance
        synthesizer.speak(utterance)
    }

    // MARK: - A provider's audio

    /// Holds a player made off the main thread until it's handed to the main one; nothing else touches it.
    private final class PreparedPlayer: @unchecked Sendable {
        let player: AVAudioPlayer
        init(_ player: AVAudioPlayer) { self.player = player }
    }

    /// Opens and buffers the audio away from the main thread, as decoding a long reply takes a moment.
    nonisolated private static func preparePlayer(_ data: Data, rate: Double) async throws -> PreparedPlayer {
        try await Task.detached(priority: .userInitiated) {
            let player = try AVAudioPlayer(data: data)
            if abs(rate - 1.0) > 0.001 {
                // Models without a speed of their own still get one, by playing faster or slower.
                player.enableRate = true
                player.rate = Float(rate)
            }
            player.prepareToPlay()
            return PreparedPlayer(player)
        }.value
    }

    private func play(_ player: AVAudioPlayer) throws {
        player.delegate = self
        audioPlayer = player
        synthesisTask = nil
        guard player.play() else {
            audioPlayer = nil
            throw TTSError.notConfigured("The voice provider sent audio that couldn't be played.")
        }
    }

    // MARK: - A realtime model

    /// Plays the reply as its sound comes in. The Mac's own voice takes over only if nothing has been
    /// heard yet; after that it would say the start twice.
    private func speakRealtime(
        _ text: String, settings: SpeechSettings, schema: OpenRouterRealtime.Schema, rate: Double, key: String,
        onFallback: @escaping @MainActor (String) -> Void
    ) {
        let token = generation
        synthesisTask = Task { [weak self] in
            do {
                for try await sound in try OpenRouterRealtime.speak(text, settings: settings, schema: schema, apiKey: key) {
                    guard let self, self.generation == token else { return }
                    if self.streamPlayer == nil {
                        self.streamPlayer = try SpeechStreamPlayer(sampleRate: OpenRouterRealtime.sampleRate, rate: rate) { [weak self] error in
                            guard let self, self.generation == token else { return }
                            self.finish(error: error)
                        }
                    }
                    self.streamPlayer?.add(sound)
                }
                guard let self, self.generation == token else { return }
                self.synthesisTask = nil
                self.streamPlayer?.complete()
            } catch {
                guard let self, self.generation == token, !(error is CancellationError) else { return }
                self.synthesisTask = nil
                if self.streamPlayer != nil { return self.finish(error: "The audio stopped part way through.") }
                onFallback(TTSService.friendlyMessage(for: error, provider: settings.provider))
                self.speakWithMac(text, settings: settings)
            }
        }
    }

    private func finish(error: String?) {
        let callback = onFinish
        onFinish = nil
        currentUtterance = nil
        audioPlayer?.delegate = nil
        audioPlayer = nil
        streamPlayer?.stop()
        streamPlayer = nil
        synthesizer?.delegate = nil
        synthesizer = nil
        synthesisTask = nil
        if said?.until == nil { said?.until = Date() }
        isSpeaking = false
        callback?(error)
    }

    // MARK: - Delegates (called on any thread)

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.utteranceEnded(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.utteranceEnded(id) }
    }

    private func utteranceEnded(_ id: ObjectIdentifier) {
        guard let currentUtterance, ObjectIdentifier(currentUtterance) == id else { return }
        finish(error: nil)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playerEnded(id, success: flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playerEnded(id, success: false) }
    }

    private func playerEnded(_ id: ObjectIdentifier, success: Bool) {
        guard let audioPlayer, ObjectIdentifier(audioPlayer) == id else { return }
        finish(error: success ? nil : "The audio stopped part way through.")
    }
}
