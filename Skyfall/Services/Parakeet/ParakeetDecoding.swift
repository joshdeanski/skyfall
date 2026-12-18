import Foundation

/// The shapes the pinned Parakeet export was traced with.
enum ParakeetAudio {
    static let sampleRate = 16_000
    /// The encoder's fixed window: 15 s.
    static let windowSamples = 240_000
    /// One encoder frame is 80 ms of audio.
    static let samplesPerFrame = 1_280
    /// Shorter than this, the model has nothing to hold on to.
    static let minimumSamples = 4_800
    static let blankToken = 8_192
    static let maxSymbolsPerFrame = 10
    static let encoderHidden = 1_024
    static let decoderHidden = 640
    static let decoderLayers = 2

    static func frameCount(for samples: Int) -> Int {
        (samples + samplesPerFrame - 1) / samplesPerFrame
    }
}

/// Where a long recording is cut into encoder windows: at the quietest moment near each limit.
enum ParakeetWindows {
    /// How far back from a window's end a cut may move to find a pause: 4 s.
    static let searchSamples = 64_000
    /// The stretch whose energy is compared: 100 ms.
    static let blockSamples = 1_600

    static func ranges(
        for samples: [Float], maxLength: Int = ParakeetAudio.windowSamples
    ) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > maxLength {
            let cut = quietestCut(in: samples, from: start, to: start + maxLength)
            ranges.append(start..<cut)
            start = cut
        }
        if start < samples.count { ranges.append(start..<samples.count) }
        return ranges
    }

    private static func quietestCut(in samples: [Float], from start: Int, to end: Int) -> Int {
        let searchStart = max(start + blockSamples, end - searchSamples)
        var cut = end
        var quietest = Float.infinity
        var blockStart = searchStart
        while blockStart + blockSamples <= end {
            let energy = meanSquare(samples[blockStart..<(blockStart + blockSamples)])
            if energy < quietest {
                quietest = energy
                cut = blockStart + blockSamples / 2
            }
            blockStart += blockSamples / 2
        }
        return cut
    }

    static func meanSquare(_ block: ArraySlice<Float>) -> Float {
        guard !block.isEmpty else { return 0 }
        return block.reduce(0) { $0 + $1 * $1 } / Float(block.count)
    }
}

/// One joint-network verdict for a frame: a token, and how many frames it covers.
struct TDTDecision: Sendable, Equatable {
    let token: Int
    let duration: Int
}

/// Greedy token-and-duration decoding. The networks are injected, so the walk is testable alone.
enum TDTGreedyDecoder {
    /// `joint` scores a frame against the current prediction; `accept` feeds an emitted token back.
    static func decode(
        frameCount: Int,
        blank: Int = ParakeetAudio.blankToken,
        maxSymbolsPerFrame: Int = ParakeetAudio.maxSymbolsPerFrame,
        joint: (Int) throws -> TDTDecision,
        accept: (Int) throws -> Void
    ) rethrows -> [Int] {
        var tokens: [Int] = []
        var frame = 0
        var symbolsAtFrame = 0
        while frame < frameCount {
            let decision = try joint(frame)
            guard decision.token != blank else {
                frame += max(decision.duration, 1)
                symbolsAtFrame = 0
                continue
            }
            tokens.append(decision.token)
            try accept(decision.token)
            if decision.duration > 0 {
                frame += decision.duration
                symbolsAtFrame = 0
                continue
            }
            symbolsAtFrame += 1
            if symbolsAtFrame >= maxSymbolsPerFrame {
                frame += 1
                symbolsAtFrame = 0
            }
        }
        return tokens
    }
}

/// Parakeet's SentencePiece vocabulary, and the text a token sequence spells.
enum ParakeetVocabulary {
    private static let wordBoundary = "\u{2581}"

    static func parse(_ data: Data) throws -> [Int: String] {
        let raw = try JSONDecoder().decode([String: String].self, from: data)
        var vocabulary: [Int: String] = [:]
        for (key, piece) in raw {
            guard let id = Int(key) else { continue }
            vocabulary[id] = piece
        }
        return vocabulary
    }

    static func text(from tokens: [Int], vocabulary: [Int: String]) -> String {
        var text = ""
        for token in tokens {
            guard let piece = vocabulary[token], !isControl(piece) else { continue }
            text += piece
        }
        return text.replacingOccurrences(of: wordBoundary, with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// `<unk>`, `<pad>` and the `<|…|>` task tags never belong in a transcript.
    private static func isControl(_ piece: String) -> Bool {
        piece.count > 2 && piece.hasPrefix("<") && piece.hasSuffix(">")
    }
}
