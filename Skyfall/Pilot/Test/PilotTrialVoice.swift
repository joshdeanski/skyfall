import AVFoundation
import Foundation

/// The person talking in a test run: a computer voice whose sound goes straight into Pilot's ears,
/// in real time, as the microphone's would. Nothing is played out loud.
final class PilotTrialVoice: @unchecked Sendable {
    /// Australian first, since that's who it was made for; the others keep it honest.
    static let voices = ["Karen", "Daniel", "Moira", "Samantha"]

    private let inlet: @Sendable ([Float]) -> Void
    private let lock = NSLock()
    private var waiting: [Float] = []
    private var lastWord: Date?
    private var feeding: Task<Void, Never>?

    init(into inlet: @escaping @Sendable ([Float]) -> Void) { self.inlet = inlet }

    func start() {
        guard feeding == nil else { return }
        feeding = Task.detached(priority: .userInitiated) { [weak self] in
            let clock = ContinuousClock()
            var due = clock.now
            while !Task.isCancelled, let self {
                self.inlet(self.next(1600))
                due += .milliseconds(100)
                try? await Task.sleep(until: due, clock: .continuous)
            }
        }
    }

    func stop() {
        feeding?.cancel()
        feeding = nil
    }

    /// A tenth of a second: what's being said, or a quiet room.
    private func next(_ count: Int) -> [Float] {
        lock.withLock {
            var piece = Array(waiting.prefix(count))
            waiting.removeFirst(piece.count)
            if !piece.isEmpty, waiting.isEmpty { lastWord = Date() }
            piece += [Float](repeating: 0, count: count - piece.count)
            return piece.map { $0 + Float.random(in: -0.001...0.001) }
        }
    }

    /// Says it, and returns when the last word was over.
    func say(_ sound: [Float]) async -> Date {
        lock.withLock { lastWord = nil; waiting += sound }
        while !Task.isCancelled {
            if let lastWord = lock.withLock({ self.lastWord }) { return lastWord }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return Date()
    }

    func hush() { lock.withLock { waiting = []; lastWord = Date() } }

    // MARK: Making the sound

    /// The words as 16 kHz sound, without silence at either end. Kept, so each is only made once.
    static func sound(of words: String, voice: String, in folder: URL) async throws -> [Float] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(voice) " + words.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined().prefix(90).description + " \(words.utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) } & 0xFFFFFF).wav"
        let file = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: file.path) {
            // "<1.4>" is a pause in the middle of what's said.
            let text = words.replacing(/<(\d+(?:\.\d+)?)>/) { "[[slnc \(Int((Double($0.1) ?? 0) * 1000))]]" }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-v", voice, "-o", file.path, "--data-format=LEI16@16000", text]
            try process.run()
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        }
        let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)) else { return [] }
        try audio.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return trimmed(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
    }

    static func trimmed(_ sound: [Float]) -> [Float] {
        guard let first = sound.firstIndex(where: { abs($0) > 0.01 }), let last = sound.lastIndex(where: { abs($0) > 0.01 }) else { return [] }
        return Array(sound[first...last])
    }
}
