import AVFoundation
import CoreML

enum ParakeetFailure: Error {
    case missingOutput(String)
    case unreadableVocabulary
}

// Unchecked: MLModel is immutable once loaded, and Core ML lets any thread predict with it.
final class ParakeetTranscriber: @unchecked Sendable {
    static let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(ParakeetAudio.sampleRate), channels: 1,
        interleaved: false)

    private let preprocessor: MLModel
    private let encoder: MLModel
    private let decoder: MLModel
    private let joint: MLModel
    private let vocabulary: [Int: String]

    private init(
        preprocessor: MLModel, encoder: MLModel, decoder: MLModel, joint: MLModel,
        vocabulary: [Int: String]
    ) {
        self.preprocessor = preprocessor
        self.encoder = encoder
        self.decoder = decoder
        self.joint = joint
        self.vocabulary = vocabulary
    }

    static func load(from directory: URL) async throws -> ParakeetTranscriber {
        let data = try Data(contentsOf: directory.appending(path: ParakeetManifest.vocabulary))
        guard let vocabulary = try? ParakeetVocabulary.parse(data), !vocabulary.isEmpty else {
            throw ParakeetFailure.unreadableVocabulary
        }
        // The mel front end is float32 maths the Neural Engine would round away.
        let preprocessor = try await model(ParakeetManifest.preprocessor, in: directory, units: .cpuOnly)
        let encoder = try await model(ParakeetManifest.encoder, in: directory, units: .cpuAndNeuralEngine)
        let decoder = try await model(ParakeetManifest.decoder, in: directory, units: .cpuAndNeuralEngine)
        let joint = try await model(ParakeetManifest.joint, in: directory, units: .cpuAndNeuralEngine)
        let transcriber = ParakeetTranscriber(
            preprocessor: preprocessor, encoder: encoder, decoder: decoder, joint: joint,
            vocabulary: vocabulary)
        // The first prediction pays the Neural Engine's one-time compile; spend it here.
        transcriber.warm()
        return transcriber
    }

    /// A silent window through the encoder, so the first real run is not the one that compiles.
    func warm() {
        _ = try? transcribe([Float](repeating: 0, count: ParakeetAudio.sampleRate))
    }

    /// 16 kHz mono samples in, text out. Each window is cut at a pause, so words are never split.
    func transcribe(_ samples: [Float]) throws -> String {
        guard samples.count >= ParakeetAudio.minimumSamples else { return "" }
        var sentences: [String] = []
        for range in ParakeetWindows.ranges(for: samples) {
            try Task.checkCancellation()
            let window = Array(samples[range])
            guard window.count >= ParakeetAudio.samplesPerFrame else { continue }
            let text = try transcribeWindow(window)
            if !text.isEmpty { sentences.append(text) }
        }
        return sentences.joined(separator: " ")
    }

    /// A fresh prediction state per window: carried across a full stop, it skipped the next sentence.
    private func transcribeWindow(_ window: [Float]) throws -> String {
        let encoded = try encode(window)
        let prediction = try Prediction(decoder: decoder)
        let tokens = try TDTGreedyDecoder.decode(
            frameCount: encoded.frames,
            joint: { frame in try decide(encoded, frame: frame, prediction: prediction) },
            accept: { token in try prediction.advance(with: token) })
        return ParakeetVocabulary.text(from: tokens, vocabulary: vocabulary)
    }

    private func encode(_ window: [Float]) throws -> EncodedWindow {
        var padded = window
        padded.append(
            contentsOf: repeatElement(0, count: max(0, ParakeetAudio.windowSamples - window.count)))
        let mel = try preprocessor.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "audio_signal": MLFeatureValue(
                    shapedArray: MLShapedArray<Float>(
                        scalars: padded, shape: [1, ParakeetAudio.windowSamples])),
                "audio_length": MLFeatureValue(
                    shapedArray: MLShapedArray<Int32>(scalars: [Int32(window.count)], shape: [1])),
            ]))
        let features = try encoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "mel": try Self.feature("mel", in: mel),
                "mel_length": try Self.feature("mel_length", in: mel),
            ]))
        guard let output = try Self.feature("encoder", in: features).multiArrayValue,
            let length = try Self.feature("encoder_length", in: features).multiArrayValue
        else { throw ParakeetFailure.missingOutput("encoder") }
        let frames = MLShapedArray<Float>(converting: output)
        let encodedLength = Int(MLShapedArray<Int32>(converting: length).scalars.first ?? 0)
        let available = frames.shape.count == 3 ? frames.shape[2] : 0
        return EncodedWindow(
            scalars: frames.scalars, timeSteps: available,
            frames: min(encodedLength, available, ParakeetAudio.frameCount(for: window.count)))
    }

    private func decide(
        _ encoded: EncodedWindow, frame: Int, prediction: Prediction
    ) throws -> TDTDecision {
        let result = try joint.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "encoder_step": MLFeatureValue(shapedArray: encoded.step(at: frame)),
                "decoder_step": prediction.output,
            ]))
        guard let token = try Self.feature("token_id", in: result).multiArrayValue,
            let duration = try Self.feature("duration", in: result).multiArrayValue
        else { throw ParakeetFailure.missingOutput("joint") }
        return TDTDecision(
            token: Int(MLShapedArray<Int32>(converting: token).scalars.first ?? 0),
            duration: Int(MLShapedArray<Int32>(converting: duration).scalars.first ?? 1))
    }

    private static func model(
        _ name: String, in directory: URL, units: MLComputeUnits
    ) async throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try await MLModel.load(
            contentsOf: directory.appending(path: name), configuration: configuration)
    }

    private static func feature(_ name: String, in provider: any MLFeatureProvider) throws
        -> MLFeatureValue
    {
        guard let value = provider.featureValue(for: name) else {
            throw ParakeetFailure.missingOutput(name)
        }
        return value
    }
}

/// The encoder's `[1, hidden, time]` output, copied out once so each frame is a plain slice.
private struct EncodedWindow {
    let scalars: [Float]
    let timeSteps: Int
    let frames: Int

    func step(at frame: Int) -> MLShapedArray<Float> {
        var step = [Float](repeating: 0, count: ParakeetAudio.encoderHidden)
        for hidden in 0..<ParakeetAudio.encoderHidden {
            step[hidden] = scalars[hidden * timeSteps + frame]
        }
        return MLShapedArray(scalars: step, shape: [1, ParakeetAudio.encoderHidden, 1])
    }
}

/// The prediction network's LSTM state and its latest projection. Blanks never advance it.
private final class Prediction {
    private let decoder: MLModel
    private var hidden: MLFeatureValue
    private var cell: MLFeatureValue
    private(set) var output: MLFeatureValue

    init(decoder: MLModel) throws {
        self.decoder = decoder
        let zeros = MLShapedArray<Float>(
            repeating: 0,
            shape: [ParakeetAudio.decoderLayers, 1, ParakeetAudio.decoderHidden])
        hidden = MLFeatureValue(shapedArray: zeros)
        cell = MLFeatureValue(shapedArray: zeros)
        output = hidden
        // The blank token doubles as start-of-sequence.
        try advance(with: ParakeetAudio.blankToken)
    }

    func advance(with token: Int) throws {
        let result = try decoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "targets": MLFeatureValue(
                    shapedArray: MLShapedArray<Int32>(scalars: [Int32(token)], shape: [1, 1])),
                "target_length": MLFeatureValue(
                    shapedArray: MLShapedArray<Int32>(scalars: [1], shape: [1])),
                "h_in": hidden,
                "c_in": cell,
            ]))
        guard let projection = result.featureValue(for: "decoder")?.multiArrayValue,
            let nextHidden = result.featureValue(for: "h_out")?.multiArrayValue,
            let nextCell = result.featureValue(for: "c_out")?.multiArrayValue
        else { throw ParakeetFailure.missingOutput("decoder") }
        // Copied into fresh arrays: Core ML may hand back strided or reused output buffers.
        output = MLFeatureValue(shapedArray: MLShapedArray<Float>(converting: projection))
        hidden = MLFeatureValue(shapedArray: MLShapedArray<Float>(converting: nextHidden))
        cell = MLFeatureValue(shapedArray: MLShapedArray<Float>(converting: nextCell))
    }
}
