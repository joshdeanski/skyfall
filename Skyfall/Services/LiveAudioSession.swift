import Foundation
import Observation
@preconcurrency import AVFoundation
@preconcurrency import Speech

/// Thread-safe hand-off from the realtime mic tap to whichever recognition request is listening.
/// Converts mic audio to the recognizer's native format (mono, usually 16 kHz): recognition quietly
/// hears nothing in multi-channel or 48 kHz buffers, which is what a Mac's built-in mic array gives.
private final class MicSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?
    private var appended = 0
    private var peak = 0
    private var listener: (@Sendable ([Float]) -> Void)?
    private var listenerConverter: AVAudioConverter?
    private var listenerSource: AVAudioFormat?
    private var count = 0

    /// How many buffers the mic has delivered. It stops rising when a headset drops out.
    var beats: Int { lock.withLock { count } }

    /// Sends the mic's sound to `listener` as 16 kHz mono samples (nil stops).
    func set(listener: (@Sendable ([Float]) -> Void)?) {
        lock.withLock {
            self.listener = listener
            listenerConverter = nil
            listenerSource = nil
        }
    }

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); defer { lock.unlock() }
        self.request = request
        targetFormat = request?.nativeAudioFormat
        converter = nil
        converterSource = nil
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        count += 1
        guard request != nil || listener != nil, let mono = Self.mono(buffer) else { return }
        if let listener { pass(mono, to: listener) }
        guard let request else { return }

        guard let target = targetFormat, target.sampleRate > 0,
              target.sampleRate != mono.format.sampleRate || target.channelCount != 1 || target.commonFormat != mono.format.commonFormat
        else {
            request.append(mono)
            return
        }
        if converter == nil || converterSource != mono.format {
            converter = AVAudioConverter(from: mono.format, to: target)
            converterSource = mono.format
        }
        guard let converter else {
            request.append(mono)
            return
        }
        let capacity = AVAudioFrameCount(Double(mono.frameLength) * target.sampleRate / mono.format.sampleRate) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return mono
        }
        if error == nil, output.frameLength > 0 {
            request.append(output)
        }
        if audioDebug {
            appended += 1
            if let samples = output.int16ChannelData {
                for i in 0..<Int(output.frameLength) { peak = max(peak, abs(Int(samples[0][i]))) }
            } else if let samples = output.floatChannelData {
                for i in 0..<Int(output.frameLength) { peak = max(peak, Int(abs(samples[0][i]) * 32767)) }
            }
            if appended == 1 || appended % 20 == 0 {
                audioLog("recognizer fed: buffers=\(appended) frames=\(output.frameLength) error=\(error?.localizedDescription ?? "none") peak16=\(peak)")
                peak = 0
            }
        }
    }

    private func pass(_ mono: AVAudioPCMBuffer, to listener: @Sendable ([Float]) -> Void) {
        let target = ParakeetTranscriber.inputFormat
        if listenerConverter == nil || listenerSource != mono.format {
            listenerConverter = target.flatMap { AVAudioConverter(from: mono.format, to: $0) }
            listenerSource = mono.format
        }
        guard let target, let listenerConverter,
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(mono.frameLength) * target.sampleRate / mono.format.sampleRate) + 256) else { return }
        var supplied = false
        var error: NSError?
        listenerConverter.convert(to: output, error: &error) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            defer { supplied = true }
            return supplied ? nil : mono
        }
        guard error == nil, output.frameLength > 0, let samples = output.floatChannelData else { return }
        listener(Array(UnsafeBufferPointer(start: samples[0], count: Int(output.frameLength))))
    }

    /// With voice processing on, the built-in mic array arrives as several channels carrying the same
    /// processed voice; keep channel 0.
    private static func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = buffer.format
        guard format.channelCount > 1 else { return buffer }
        guard let source = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let destination = mono.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        if format.isInterleaved {
            let stride = Int(format.channelCount)
            for frame in 0..<frames { destination[0][frame] = source[0][frame * stride] }
        } else {
            destination[0].update(from: source[0], count: frames)
        }
        mono.frameLength = buffer.frameLength
        return mono
    }
}

/// One continuous, call-style audio connection for Voice mode.
///
/// A single `AVAudioEngine` with voice processing keeps the microphone open and plays the
/// assistant's voice through the same engine, so:
/// - the mic never toggles between turns (Bluetooth headsets stay in one mode, no volume HUD flicker),
/// - echo cancellation removes the assistant's own voice from the mic, so you can talk over it.
@MainActor
@Observable
final class LiveAudioSession {
    private(set) var isRunning = false
    /// Smoothed 0…1 microphone level.
    private(set) var inputLevel: Double = 0
    /// Smoothed 0…1 level of what the session is playing.
    private(set) var outputLevel: Double = 0

    /// Every playback buffer is converted to this before scheduling on the player node.
    @ObservationIgnored let playFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var timePitch: AVAudioUnitTimePitch?
    @ObservationIgnored private let sink = MicSink()
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var converters: [String: AVAudioConverter] = [:]
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var routeChangedAt: ContinuousClock.Instant?
    /// Told when the mic had to be restarted, and when it couldn't be brought back (`lost`).
    @ObservationIgnored var onTrouble: (@MainActor (_ what: String, _ lost: Bool) -> Void)?

    // Playback bookkeeping
    @ObservationIgnored private var playbackGeneration = 0
    @ObservationIgnored private var pendingBuffers = 0
    @ObservationIgnored private var inputEnded = false
    @ObservationIgnored private var onPlaybackFinished: (@MainActor (String?) -> Void)?

    // MARK: Lifecycle

    /// Opens the mic and speaker path. Returns an error message on failure.
    func start() -> String? {
        if isRunning { return nil }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard input.inputFormat(forBus: 0).channelCount > 0 else { return "No microphone input is available." }

        // Echo cancellation for a hands-free call; fine to continue without it.
        PilotLagLog.step("audio: engine made, mic found")
        let skipVoiceProcessing = ProcessInfo.processInfo.environment["LUMEN_NO_VP"] != nil
        if !skipVoiceProcessing, (try? input.setVoiceProcessingEnabled(true)) != nil {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        PilotLagLog.step("audio: echo cancellation on")

        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: playFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: playFormat)

        self.engine = engine
        self.player = player
        self.timePitch = pitch
        installTaps()

        engine.prepare()
        PilotLagLog.step("audio: engine prepared")
        do {
            try engine.start()
            PilotLagLog.step("audio: engine started")
        } catch {
            removeTaps()
            self.engine = nil
            self.player = nil
            self.timePitch = nil
            return "Couldn't start the microphone. \(error.localizedDescription)"
        }
        player.play()
        isRunning = true
        audioLog("session started: in=\(input.inputFormat(forBus: 0)) vp=\(input.isVoiceProcessingEnabled)")

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.routeChangedAt = .now }
        }
        watch()
        return nil
    }

    func stop() {
        startGeneration += 1
        stopPlayback()
        watchdog?.cancel()
        watchdog = nil
        routeChangedAt = nil
        sink.set(nil)
        sink.set(listener: nil)
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        removeTaps()
        player?.stop()
        engine?.stop()
        PilotLagLog.step("audio: engine stopped")
        try? engine?.inputNode.setVoiceProcessingEnabled(false)
        PilotLagLog.step("audio: echo cancellation off")
        engine = nil
        player = nil
        timePitch = nil
        converters.removeAll()
        isRunning = false
        inputLevel = 0
        outputLevel = 0
    }

    // MARK: Starting and stopping off the main thread

    /// Whether `startInBackground` turns on the system's echo cancellation. Voice mode needs it, as
    /// it plays its own voice through this engine. Pilot has its own echo filter, and turning it on
    /// held the main thread for 1.1 to 2.5 s (off: 0.6 to 2.4 s).
    @ObservationIgnored var usesVoiceProcessing = true
    /// Raised by every stop, so a start still under way knows it's no longer wanted.
    @ObservationIgnored private var startGeneration = 0
    /// All the slow engine work happens here, one job at a time, so a stop and the next start
    /// never overlap on the sound device.
    nonisolated private static let engineQueue = DispatchQueue(label: "skyfall.audio.engine", qos: .userInitiated)

    private struct Built: @unchecked Sendable {
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let pitch: AVAudioUnitTimePitch?
    }

    private enum Outcome: @unchecked Sendable {
        case built(Built)
        case failed(String)
    }

    /// Does what `start` does, but finds the mic, sets it up and starts it off the main thread, so
    /// nothing on screen waits for it. Returns an error message on failure.
    func startInBackground() async -> String? {
        if isRunning { return nil }
        startGeneration += 1
        let generation = startGeneration
        let voiceProcessing = usesVoiceProcessing && ProcessInfo.processInfo.environment["LUMEN_NO_VP"] == nil
        let (onInput, onOutput) = levelHandlers()
        let sink = sink, playFormat = playFormat
        let outcome: Outcome = await withCheckedContinuation { continuation in
            Self.engineQueue.async {
                continuation.resume(returning: Self.build(voiceProcessing: voiceProcessing, sink: sink, playFormat: playFormat, onInput: onInput, onOutput: onOutput))
            }
        }
        switch outcome {
        case .failed(let message):
            return message
        case .built(let built):
            guard generation == startGeneration, !isRunning else {
                // Stopped while it was starting: put it away again, quietly.
                Self.engineQueue.async { Self.tearDown(built) }
                return nil
            }
            engine = built.engine
            player = built.player
            timePitch = built.pitch
            isRunning = true
            audioLog("session started in the background: in=\(built.engine.inputNode.inputFormat(forBus: 0)) vp=\(voiceProcessing)")
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: built.engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.routeChangedAt = .now }
            }
            watch()
            return nil
        }
    }

    /// Does what `stop` does, with stopping the engine (and echo cancellation) off the main thread.
    func stopInBackground() {
        guard let engine, let player else { return stop() }
        let built = Built(engine: engine, player: player, pitch: timePitch)
        // Taken out first, so `stop` only does the bookkeeping.
        self.engine = nil
        self.player = nil
        self.timePitch = nil
        stop()
        Self.engineQueue.async { Self.tearDown(built) }
    }

    nonisolated private static func build(
        voiceProcessing: Bool,
        sink: MicSink,
        playFormat: AVAudioFormat,
        onInput: @escaping @Sendable (Double) -> Void,
        onOutput: @escaping @Sendable (Double) -> Void
    ) -> Outcome {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard input.inputFormat(forBus: 0).channelCount > 0 else { return .failed("No microphone input is available.") }
        PilotLagLog.note("audio (background): engine made, mic found")
        if voiceProcessing, (try? input.setVoiceProcessingEnabled(true)) != nil {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            PilotLagLog.note("audio (background): echo cancellation on")
        }
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: playFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: playFormat)
        installMicTap(on: input, sink: sink, onLevel: onInput)
        installLevelTap(on: engine.mainMixerNode, onLevel: onOutput)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.mainMixerNode.removeTap(onBus: 0)
            return .failed("Couldn't start the microphone. \(error.localizedDescription)")
        }
        player.play()
        PilotLagLog.note("audio (background): engine started")
        return .built(Built(engine: engine, player: player, pitch: pitch))
    }

    nonisolated private static func tearDown(_ built: Built) {
        built.engine.inputNode.removeTap(onBus: 0)
        built.engine.mainMixerNode.removeTap(onBus: 0)
        built.player.stop()
        built.engine.stop()
        PilotLagLog.note("audio (background): engine stopped")
        if built.engine.inputNode.isVoiceProcessingEnabled {
            try? built.engine.inputNode.setVoiceProcessingEnabled(false)
            PilotLagLog.note("audio (background): echo cancellation off")
        }
    }

    /// A Bluetooth headset takes a second or two to switch into its call profile and send sound.
    private static let firstSoundGrace: Duration = .seconds(3)
    private static let stallLimit: Duration = .milliseconds(1500)
    /// A route change posts a burst of notices; restarting in the middle restarts the switch.
    private static let routeSettle: Duration = .milliseconds(300)
    private static let mostRestarts = 4

    /// Keeps the mic alive through headsets connecting, switching mode or dropping out. One loop
    /// owns every restart, so a route change and a stall never race each other.
    private func watch() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            var lastBeat = self?.sink.beats ?? 0
            var lastSound = ContinuousClock.now
            var lastRestart = ContinuousClock.now
            var heardSound = false
            var restarts = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, self.isRunning else { return }
                let beat = self.sink.beats
                if beat != lastBeat {
                    lastBeat = beat
                    lastSound = .now
                    heardSound = true
                    if lastRestart.duration(to: .now) > .seconds(10) { restarts = 0 }
                }
                var reason: String?
                if let changedAt = self.routeChangedAt {
                    guard changedAt.duration(to: .now) >= Self.routeSettle else { continue }
                    self.routeChangedAt = nil
                    // Starting up posts one too; if sound is flowing there's nothing to mend.
                    if self.engine?.isRunning != true || lastSound.duration(to: .now) > .milliseconds(250) { reason = "the sound device changed" }
                } else if lastSound.duration(to: .now) > (heardSound ? Self.stallLimit : Self.firstSoundGrace) {
                    reason = "it went quiet"
                }
                guard let reason else { continue }
                guard restarts < Self.mostRestarts else {
                    self.stop()
                    self.onTrouble?("The microphone stopped working (\(reason)).", true)
                    return
                }
                restarts += 1
                self.onTrouble?("Restarted the microphone: \(reason).", false)
                self.restart()
                lastSound = .now
                lastRestart = .now
                heardSound = false
            }
        }
    }

    /// Restarts the same engine on the device it now has: a new one would renegotiate it again.
    private func restart() {
        guard isRunning, let engine, let player else { return }
        let hadPlayback = onPlaybackFinished != nil
        removeTaps()
        if engine.isRunning { engine.stop() }
        installTaps()
        engine.prepare()
        // If it can't start yet, the watchdog tries again.
        guard (try? engine.start()) != nil else { return }
        player.play()
        // Scheduled audio is dropped on reconfiguration; end the turn rather than hang.
        if hadPlayback { finishPlayback(error: nil) }
    }

    // MARK: Microphone

    /// Routes mic audio into `request` (nil stops feeding).
    func feed(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        audioLog("feed \(request == nil ? "off" : "on")")
        sink.set(request)
    }

    /// Hands everything the mic hears to `listener`, as 16 kHz mono samples, on the audio thread.
    func listen(_ listener: (@Sendable ([Float]) -> Void)?) {
        sink.set(listener: listener)
    }

    private func installTaps() {
        guard let engine else { return }
        let (onInput, onOutput) = levelHandlers()
        Self.installMicTap(on: engine.inputNode, sink: sink, onLevel: onInput)
        Self.installLevelTap(on: engine.mainMixerNode, onLevel: onOutput)
    }

    /// What the taps call with each buffer's level, from the audio thread.
    private func levelHandlers() -> (input: @Sendable (Double) -> Void, output: @Sendable (Double) -> Void) {
        let onInput: @Sendable (Double) -> Void = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.inputLevel = min(1, max(level, self.inputLevel * 0.80))
            }
        }
        let onOutput: @Sendable (Double) -> Void = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.outputLevel = min(1, max(level, self.outputLevel * 0.74))
            }
        }
        return (onInput, onOutput)
    }

    private func removeTaps() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.mainMixerNode.removeTap(onBus: 0)
    }

    // MARK: Playback

    /// Starts a new spoken turn. Buffers are added with `enqueue`, then `endOfInput()`;
    /// `onFinish` fires once everything has played (or with an error).
    func beginPlayback(rate: Double = 1, onFinish: @escaping @MainActor (String?) -> Void) {
        stopPlayback()
        playbackGeneration += 1
        pendingBuffers = 0
        inputEnded = false
        onPlaybackFinished = onFinish
        timePitch?.rate = Float(min(max(rate, 0.5), 2.0))
        if let player, !player.isPlaying { player.play() }
    }

    func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard onPlaybackFinished != nil, let player, buffer.frameLength > 0,
              let converted = convert(buffer) else { return }
        let generation = playbackGeneration
        pendingBuffers += 1
        player.scheduleBuffer(converted, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.pendingBuffers -= 1
                self.checkPlaybackDone()
            }
        }
    }

    func endOfInput() {
        inputEnded = true
        checkPlaybackDone()
    }

    func failPlayback(_ message: String) {
        finishPlayback(error: message)
    }

    /// Cuts off whatever is playing without calling the finish handler.
    func stopPlayback() {
        playbackGeneration += 1
        onPlaybackFinished = nil
        pendingBuffers = 0
        inputEnded = false
        if let player {
            player.stop()
            if isRunning { player.play() }
        }
        outputLevel = 0
    }

    private func checkPlaybackDone() {
        if inputEnded, pendingBuffers <= 0 { finishPlayback(error: nil) }
    }

    private func finishPlayback(error: String?) {
        let callback = onPlaybackFinished
        onPlaybackFinished = nil
        playbackGeneration += 1
        pendingBuffers = 0
        inputEnded = false
        outputLevel = 0
        callback?(error)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let source = buffer.format
        if source == playFormat { return buffer }
        let key = "\(source.sampleRate)-\(source.channelCount)-\(source.commonFormat.rawValue)-\(source.isInterleaved)"
        let converter: AVAudioConverter
        if let cached = converters[key] {
            converter = cached
        } else {
            guard let made = AVAudioConverter(from: source, to: playFormat) else { return nil }
            converters[key] = made
            converter = made
        }
        let ratio = playFormat.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error != nil || output.frameLength == 0 { return nil }
        return output
    }

    // MARK: Realtime taps (nonisolated: AVFAudio calls them on its own queue)

    nonisolated private static func installMicTap(
        on input: AVAudioInputNode,
        sink: MicSink,
        onLevel: @escaping @Sendable (Double) -> Void
    ) {
        nonisolated(unsafe) var count = 0
        nonisolated(unsafe) var peak: Float = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in
            sink.append(buffer)
            onLevel(level(of: buffer))
            if audioDebug, let channels = buffer.floatChannelData {
                count += 1
                for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[0][i])) }
                if count == 1 || count % 100 == 0 {
                    audioLog("mic buffers=\(count) frames=\(buffer.frameLength) ch=\(buffer.format.channelCount) peak=\(peak)")
                    peak = 0
                }
            }
        }
    }

    nonisolated private static func installLevelTap(
        on mixer: AVAudioMixerNode,
        onLevel: @escaping @Sendable (Double) -> Void
    ) {
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in
            onLevel(level(of: buffer, floorDB: -46, rangeDB: 40))
        }
    }

    nonisolated private static func level(of buffer: AVAudioPCMBuffer, floorDB: Float = -55, rangeDB: Float = 45) -> Double {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count {
            let value = samples[index]
            sum += value * value
        }
        let rms = sqrt(sum / Float(count))
        let db = 20 * log10(max(rms, 0.00001))
        return Double(min(1, max(0, (db - floorDB) / rangeDB)))
    }
}

/// Speech recognition fed by a `LiveAudioSession` instead of opening its own microphone.
@MainActor
final class LiveTranscriber {
    /// Must be kept alive for the whole recognition task; a released recognizer stops hearing.
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var onUpdate: (@MainActor (String) -> Void)?
    private var onFinish: (@MainActor (String) -> Void)?
    private var latest = ""
    private(set) var isActive = false

    /// Starts recognizing whatever the session hears. Returns an error message on failure.
    func start(
        session: LiveAudioSession,
        onUpdate: @escaping @MainActor (String) -> Void,
        onFinish: @escaping @MainActor (String) -> Void
    ) -> String? {
        cancel(session: session)
        guard let recognizer = SpeechRecognizerFactory.make() else {
            return "Speech recognition isn't available on this Mac."
        }
        guard recognizer.isAvailable else {
            return "Speech recognition is temporarily unavailable. Try again in a moment."
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        // Prefer on-device, but don't require it: a missing or mismatched on-device model
        // otherwise answers every request with "no speech detected".
        request.requiresOnDeviceRecognition = false
        self.recognizer = recognizer
        self.request = request
        self.onUpdate = onUpdate
        self.onFinish = onFinish
        latest = ""
        isActive = true
        audioLog("transcriber start (on-device: \(request.requiresOnDeviceRecognition), native: \(request.nativeAudioFormat))")
        task = Self.recognize(recognizer: recognizer, request: request) { @Sendable [weak self] text, isFinal, failed in
            Task { @MainActor [weak self] in self?.handle(text: text, isFinal: isFinal, failed: failed) }
        }
        session.feed(request)
        return nil
    }

    /// Stops listening and asks for the final transcript (delivered through `onFinish`).
    func finish(session: LiveAudioSession) {
        guard isActive else { return }
        session.feed(nil)
        request?.endAudio()
    }

    func cancel(session: LiveAudioSession) {
        session.feed(nil)
        isActive = false
        onUpdate = nil
        onFinish = nil
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    private func handle(text: String?, isFinal: Bool, failed: Bool) {
        audioLog("recognition: final=\(isFinal) failed=\(failed) active=\(isActive) text=\(text ?? "nil")")
        guard isActive else { return }
        if let text, !text.isEmpty {
            latest = text
            onUpdate?(text)
        }
        if isFinal || failed {
            let finish = onFinish
            isActive = false
            onUpdate = nil
            onFinish = nil
            task = nil
            request = nil
            finish?(latest)
        }
    }

    nonisolated private static func recognize(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (_ text: String?, _ isFinal: Bool, _ failed: Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            if let error { audioLog("recognition error: \(error.localizedDescription)") }
            onEvent(text, isFinal, error != nil && !isFinal)
        }
    }
}
