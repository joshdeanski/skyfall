import Foundation
import Observation
@preconcurrency import AVFoundation
@preconcurrency import Speech

/// Final class wrapper so the audio render thread can hand buffers to the recognizer safely.
private final class RecognitionRequestBox: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest

    init(_ request: SFSpeechAudioBufferRecognitionRequest) {
        self.request = request
    }
}

/// Set `LUMEN_AUDIO_DEBUG=1` to print mic lifecycle events to stdout.
nonisolated(unsafe) let audioDebug = ProcessInfo.processInfo.environment["LUMEN_AUDIO_DEBUG"] != nil
nonisolated func audioLog(_ message: @autoclosure () -> String) {
    guard audioDebug else { return }
    print("[audio] \(message())")
    fflush(stdout)
}

/// Picks the speech recognizer for the Mac's own language (e.g. English (Australia)), falling back to
/// US English. Asking for en-US on a Mac set to another English variant can silently hear nothing.
enum SpeechRecognizerFactory {
    static func make() -> SFSpeechRecognizer? {
        var candidates: [Locale] = []
        if Locale.current.language.languageCode?.identifier == "ja" {
            candidates.append(Locale(identifier: "ja-JP"))
        }
        candidates.append(Locale.current)
        for identifier in Locale.preferredLanguages {
            candidates.append(Locale(identifier: identifier))
        }
        candidates.append(Locale(identifier: "en-US"))
        let supported = SFSpeechRecognizer.supportedLocales()
        for locale in candidates {
            let match = supported.first { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
            if let match, let recognizer = SFSpeechRecognizer(locale: match) {
                audioLog("speech recognizer: \(match.identifier) onDevice=\(recognizer.supportsOnDeviceRecognition) available=\(recognizer.isAvailable)")
                return recognizer
            }
        }
        return SFSpeechRecognizer()
    }
}

/// On-device dictation using Apple's Speech framework. Audio never leaves the Mac when on-device recognition is available.
@MainActor
@Observable
final class SpeechDictator {
    var isRecording = false
    var isPreparing = false
    /// Smoothed 0…1 microphone input level used by the voice orb while listening.
    var inputLevel: Double = 0

    /// Recreated for every session: an engine caches the mic format, and that goes stale when
    /// something else (e.g. the barge-in monitor's voice processing) reconfigures the input device.
    @ObservationIgnored private var engine = AVAudioEngine()
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var baseText = ""
    @ObservationIgnored private var onUpdate: (@MainActor (String) -> Void)?
    @ObservationIgnored private var onFinish: (@MainActor (String) -> Void)?
    // Capture plumbing kept so the mic can be rebuilt mid-session (Bluetooth headsets switch
    // sample rate when the mic opens, and AVAudioEngine silently stops on that reconfiguration).
    @ObservationIgnored private var box: RecognitionRequestBox?
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var lastBufferAt = Date.distantPast
    @ObservationIgnored private var restarts = 0
    @ObservationIgnored private var isRestarting = false
    @ObservationIgnored private var loggedFirstBuffer = false

    func toggle(baseText: String, onUpdate: @escaping @MainActor (String) -> Void) async -> String? {
        if isRecording {
            stop()
            return nil
        }
        return await start(baseText: baseText, onUpdate: onUpdate)
    }

    func start(
        baseText: String,
        onUpdate: @escaping @MainActor (String) -> Void,
        onFinish: (@MainActor (String) -> Void)? = nil
    ) async -> String? {
        guard !isPreparing else { return nil }
        isPreparing = true
        defer { isPreparing = false }

        if let permissionError = await requestPermissions() {
            return permissionError
        }

        // Clear any previous session.
        task?.cancel()
        task = nil
        request = nil
        self.onFinish = nil

        let recognizer = SpeechRecognizerFactory.make()
        guard let recognizer else {
            return "Speech recognition isn't available on this Mac."
        }
        guard recognizer.isAvailable else {
            return "Speech recognition is temporarily unavailable. Check your connection or try again in a moment."
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        // Prefer on-device, but don't require it: a missing or mismatched on-device model
        // otherwise answers every request with "no speech detected".
        request.requiresOnDeviceRecognition = false

        let box = RecognitionRequestBox(request)
        self.box = box
        inputLevel = 0
        restarts = 0

        // Start the recognizer before opening the mic: spinning up on-device recognition can
        // reconfigure the audio device, which stops an engine that's already running.
        self.recognizer = recognizer
        self.request = request
        self.baseText = baseText
        self.onUpdate = onUpdate
        self.onFinish = onFinish
        task = Self.startRecognition(recognizer: recognizer, request: request) { @Sendable [weak self] text, isFinal, failed in
            Task { @MainActor [weak self] in
                self?.handleRecognition(text: text, isFinal: isFinal, failed: failed)
            }
        }
        audioLog("recognition task started")
        try? await Task.sleep(for: .milliseconds(250))

        isRecording = true
        if let error = await startCapture(box: box) {
            isRecording = false
            self.box = nil
            task?.cancel()
            task = nil
            self.request = nil
            self.onFinish = nil
            self.onUpdate = nil
            return error
        }
        startWatchdog()
        return nil
    }

    /// Opens the mic on a fresh engine and feeds `box`. Returns an error message on failure.
    private func startCapture(box: RecognitionRequestBox) async -> String? {
        removeConfigObserver()
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        engine = AVAudioEngine()
        let inputNode = engine.inputNode
        guard inputNode.inputFormat(forBus: 0).channelCount > 0 else {
            return "No microphone input is available."
        }
        loggedFirstBuffer = false
        audioLog("mic auth=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) device=\(AVCaptureDevice.default(for: .audio)?.localizedName ?? "none")")
        installTap()
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            return "Couldn't start the microphone. \(error.localizedDescription)"
        }
        lastBufferAt = Date()
        audioLog("engine started running=\(engine.isRunning)")
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.handleConfigurationChange() }
        }
        return nil
    }

    /// Installs the mic tap with no fixed format, so it always matches what the device is actually
    /// producing. (A fixed format raises an exception or silently fails while a Bluetooth headset
    /// is switching between its playback and microphone modes.)
    private func installTap() {
        guard let box else { return }
        let onBuffer: @Sendable (Double) -> Void = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.loggedFirstBuffer {
                    self.loggedFirstBuffer = true
                    audioLog("first buffer received, level \(level)")
                }
                self.lastBufferAt = Date()
                guard self.isRecording else { return }
                self.inputLevel = min(1.0, max(level, self.inputLevel * 0.80))
            }
        }
        engine.inputNode.removeTap(onBus: 0)
        Self.installAudioTap(on: engine.inputNode, box: box, onLevel: onBuffer)
    }

    /// Bluetooth headsets (and other apps' audio) can reconfigure the device right after the mic opens.
    /// Often the engine keeps running; if it stopped, restart it in place before rebuilding anything,
    /// since a rebuild can itself trigger another change.
    private func handleConfigurationChange() async {
        guard isRecording, !isRestarting else { return }
        audioLog("configuration changed: running=\(engine.isRunning) hw=\(engine.inputNode.inputFormat(forBus: 0).sampleRate)Hz")
        // Give the device a moment to finish switching, then re-tap with its new format.
        try? await Task.sleep(for: .milliseconds(120))
        guard isRecording, !isRestarting else { return }
        if engine.isRunning { engine.stop() }
        installTap()
        engine.prepare()
        if (try? engine.start()) != nil {
            audioLog("re-tapped and restarted in place")
            lastBufferAt = Date()
        } else {
            await restartCapture()
        }
    }

    /// The device changed under us (or stopped delivering audio): rebuild capture and keep feeding
    /// the same recognition request, so the transcript continues.
    private func restartCapture() async {
        guard isRecording, !isRestarting, let box, restarts < 4 else { return }
        isRestarting = true
        defer { isRestarting = false }
        restarts += 1
        audioLog("restarting capture (#\(restarts))")
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        try? await Task.sleep(for: .milliseconds(150))
        guard isRecording else { return }
        _ = await startCapture(box: box)
    }

    /// Restarts capture if no audio buffers arrive for a while after the engine claims it's running.
    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, self.isRecording else { return }
                if !self.isRestarting, Date().timeIntervalSince(self.lastBufferAt) > 1.2 {
                    await self.restartCapture()
                }
            }
        }
    }

    private func removeConfigObserver() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
    }

    private func tearDownCapture() {
        watchdog?.cancel()
        watchdog = nil
        removeConfigObserver()
        box = nil
    }

    // MARK: - Nonisolated audio/recognition plumbing

    /// AVFAudio invokes the tap block on its realtime messenger queue. Keeping installation in a
    /// nonisolated helper with a `@Sendable` closure prevents Swift from isolating the block to
    /// the main actor, which would trap in `_swift_task_checkIsolatedSwift` on the first buffer.
    nonisolated private static func installAudioTap(
        on inputNode: AVAudioInputNode,
        box: RecognitionRequestBox,
        onLevel: @escaping @Sendable (Double) -> Void
    ) {
        nonisolated(unsafe) var tapCount = 0
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in
            tapCount += 1
            if tapCount == 1 || tapCount == 50 { audioLog("tap callback #\(tapCount) frames=\(buffer.frameLength)") }
            box.request.append(buffer)
            if let channels = buffer.floatChannelData, buffer.frameLength > 0 {
                let samples = channels[0]
                let count = Int(buffer.frameLength)
                var sum: Float = 0
                for index in 0..<count {
                    let value = samples[index]
                    sum += value * value
                }
                let rms = sqrt(sum / Float(count))
                let db = 20 * log10(max(rms, 0.00001))
                let level = Double(min(1, max(0, (db + 55) / 45)))
                onLevel(level)
            }
        }
    }

    /// Speech delivers recognition updates on an arbitrary queue, so read the result there and
    /// hop back to the main actor explicitly.
    nonisolated private static func startRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (_ text: String?, _ isFinal: Bool, _ failed: Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil && !isFinal
            onEvent(text, isFinal, failed)
        }
    }

    func stop() {
        guard isRecording || engine.isRunning else { return }
        tearDownCapture()
        isRecording = false
        inputLevel = 0
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
    }

    func cancel() {
        tearDownCapture()
        isRecording = false
        inputLevel = 0
        // Only asking for the input node already opens the microphone. The composer calls this
        // when it closes, and Skyfall then hung on quitting if the microphone wasn't available.
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        onFinish = nil
        onUpdate = nil
        task?.cancel()
        request = nil
        task = nil
    }

    private func handleRecognition(text: String?, isFinal: Bool, failed: Bool) {
        var combined: String?
        if let text, !text.isEmpty, isRecording || isFinal {
            let prefix = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
            let separator: String
            if prefix.isEmpty || prefix.hasSuffix("\n") || prefix.hasSuffix(" ") {
                separator = ""
            } else {
                separator = " "
            }
            let value = prefix + separator + text
            combined = value
            onUpdate?(value)
        }
        if isFinal || failed {
            if isRecording { stop() }
            request = nil
            task = nil
            let finish = onFinish
            onFinish = nil
            if let finish {
                let prefix = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
                finish(combined ?? prefix)
            }
        }
    }

    func requestPermissions() async -> String? {
        let speechStatus = await Self.speechAuthorizationStatus()
        guard speechStatus == .authorized else {
            return "Speech recognition permission is needed. Allow it in System Settings → Privacy & Security → Speech Recognition."
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micStatus {
        case .authorized:
            break
        case .notDetermined:
            let granted = await Self.requestMicrophoneAccess()
            if !granted {
                return "Microphone access is needed for dictation. Allow it in System Settings → Privacy & Security → Microphone."
            }
        case .denied, .restricted:
            return "Microphone access is off. Enable it in System Settings → Privacy & Security → Microphone."
        @unknown default:
            return "Microphone access isn't available."
        }
        return nil
    }

    // These helpers stay nonisolated: TCC invokes its callbacks on arbitrary queues.
    nonisolated private static func speechAuthorizationStatus() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
