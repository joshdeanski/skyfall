@preconcurrency import AVFoundation
import Foundation

/// Plays a reply while its sound is still coming in, at any speed. Made for one reply and let go after it.
@MainActor
final class SpeechStreamPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let speed = AVAudioUnitTimePitch()
    private let format: AVAudioFormat
    /// What hasn't been heard yet, in order, so it can be queued again if the speakers change.
    private var waiting: [(id: Int, buffer: AVAudioPCMBuffer)] = []
    private var nextID = 0
    /// Goes up each time everything is queued again, so what the old queue reports is ignored.
    private var round = 0
    private var odd = Data()
    private var isComplete = false
    private var isOver = false
    private var change: (any NSObjectProtocol)?
    private let onEnd: @MainActor (String?) -> Void

    init(sampleRate: Int, rate: Double, onEnd: @escaping @MainActor (String?) -> Void) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false) else {
            throw TTSError.emptyAudio
        }
        self.format = format
        self.onEnd = onEnd
        speed.rate = Float(rate)
        engine.attach(node)
        engine.attach(speed)
        engine.connect(node, to: speed, format: format)
        engine.connect(speed, to: engine.mainMixerNode, format: format)
        try engine.start()
        node.play()
        change = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.startAgain() }
        }
    }

    /// Queues 16-bit little-endian mono PCM. A sample cut in half between two pieces is put back together.
    func add(_ pcm: Data) {
        guard !isOver else { return }
        let samples = Self.samples(pcm, odd: &odd)
        // Short buffers, so little is heard twice if the queue has to be played again.
        for start in stride(from: 0, to: samples.count, by: 4_800) {
            let part = samples[start..<min(start + 4_800, samples.count)]
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(part.count)), let channel = buffer.floatChannelData?[0] else { continue }
            buffer.frameLength = AVAudioFrameCount(part.count)
            for (index, sample) in part.enumerated() { channel[index] = sample }
            nextID += 1
            waiting.append((nextID, buffer))
            queue(nextID, buffer)
        }
    }

    /// No more is coming: it's over once what's queued has been heard.
    func complete() {
        isComplete = true
        endIfHeard()
    }

    func stop() {
        guard !isOver else { return }
        isOver = true
        waiting = []
        if let change { NotificationCenter.default.removeObserver(change) }
        change = nil
        node.stop()
        engine.stop()
    }

    nonisolated static func samples(_ pcm: Data, odd: inout Data) -> [Float] {
        let bytes = [UInt8](odd + pcm)
        odd = bytes.count % 2 == 1 ? Data(bytes.suffix(1)) : Data()
        return stride(from: 0, to: bytes.count - 1, by: 2).map { Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32_768 }
    }

    private func queue(_ id: Int, _ buffer: AVAudioPCMBuffer) {
        let round = round
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.heard(id, round: round) }
        }
    }

    private func heard(_ id: Int, round: Int) {
        guard round == self.round, !isOver else { return }
        waiting.removeAll { $0.id == id }
        endIfHeard()
    }

    private func endIfHeard() {
        guard isComplete, waiting.isEmpty, !isOver else { return }
        stop()
        onEnd(nil)
    }

    /// The speakers changed (headphones in or out, a new sample rate), which stops the engine: carry on
    /// from what hadn't been heard.
    private func startAgain() {
        guard !isOver else { return }
        round += 1
        node.stop()
        do {
            try engine.start()
        } catch {
            stop()
            return onEnd("The audio stopped part way through.")
        }
        for (id, buffer) in waiting { queue(id, buffer) }
        node.play()
        endIfHeard()
    }
}
