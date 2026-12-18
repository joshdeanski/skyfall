import Foundation

/// The pinned Parakeet TDT 0.6B v3 Core ML files. A new revision installs into a new directory.
enum ParakeetManifest {
    static let repository = "FluidInference/parakeet-tdt-0.6b-v3-coreml"
    static let revision = "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe"
    static let displayName = "Parakeet TDT 0.6B v3"

    static let preprocessor = "Preprocessor.mlmodelc"
    static let encoder = "Encoder.mlmodelc"
    static let decoder = "Decoder.mlmodelc"
    static let joint = "JointDecision.mlmodelc"
    static let vocabulary = "parakeet_vocab.json"

    struct File: Sendable, Equatable {
        let path: String
        let size: Int64
        let sha256: String
    }

    static let files: [File] = [
        File(
            path: "Preprocessor.mlmodelc/analytics/coremldata.bin", size: 243,
            sha256: "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
        File(
            path: "Preprocessor.mlmodelc/coremldata.bin", size: 486,
            sha256: "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
        File(
            path: "Preprocessor.mlmodelc/metadata.json", size: 2841,
            sha256: "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
        File(
            path: "Preprocessor.mlmodelc/model.mil", size: 28181,
            sha256: "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
        File(
            path: "Preprocessor.mlmodelc/weights/weight.bin", size: 491_072,
            sha256: "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
        File(
            path: "Encoder.mlmodelc/analytics/coremldata.bin", size: 243,
            sha256: "42e638870d73f26b332918a3496ce36793fbb413a81cbd3d16ba01328637a105"),
        File(
            path: "Encoder.mlmodelc/coremldata.bin", size: 485,
            sha256: "d48034a167a82e88fc3df64f60af963ab3983538271175b8319e7d5720a0fb86"),
        File(
            path: "Encoder.mlmodelc/metadata.json", size: 2921,
            sha256: "da24da9cca943fb29d7fa8e376d57fca7cb3aa08ca51b956b0b0e56813f087e9"),
        File(
            path: "Encoder.mlmodelc/model.mil", size: 959_769,
            sha256: "ed7b19156ca29fa7dfd6891deb9fda4b0e8893f68597c985d135736546a43808"),
        File(
            path: "Encoder.mlmodelc/weights/weight.bin", size: 445_187_200,
            sha256: "e2020f323703477a5b21d7c2d282c403e371afb5962e79877e3033e73ba6f421"),
        File(
            path: "Decoder.mlmodelc/analytics/coremldata.bin", size: 243,
            sha256: "4238c4e81ecd0dc94bd7dfbb60f7e2cc824107c1ffe0387b8607b72833dba350"),
        File(
            path: "Decoder.mlmodelc/coremldata.bin", size: 554,
            sha256: "18647af085d87bd8f3121c8a9b4d4564c1ede038dab63d295b4e745cf2d7fb99"),
        File(
            path: "Decoder.mlmodelc/metadata.json", size: 3427,
            sha256: "a39e93cd8371b8ded92635c7804fcd0590f0d1dd9415c6d19a0484be073077d9"),
        File(
            path: "Decoder.mlmodelc/model.mil", size: 13110,
            sha256: "ef2a0a281695398a62fde86ac269c68f73d5b578d7ed3b31f2ba91a2d1ea1f35"),
        File(
            path: "Decoder.mlmodelc/weights/weight.bin", size: 23_604_992,
            sha256: "48adf0f0d47c406c8253d4f7fef967436a39da14f5a65e66d5a4b407be355d41"),
        File(
            path: "JointDecision.mlmodelc/analytics/coremldata.bin", size: 243,
            sha256: "bc69ef031ed427e888b1f3889d13eb373655edd5ac9927de20b5dae281b636b7"),
        File(
            path: "JointDecision.mlmodelc/coremldata.bin", size: 534,
            sha256: "f56ded0404498e666ffcd84dda0c393924fc3581345ad03e41429ff560cb97b6"),
        File(
            path: "JointDecision.mlmodelc/metadata.json", size: 2936,
            sha256: "3044edab5e4ee331d37cef7100074653c944a0e58184ab618aab183a0e0707bc"),
        File(
            path: "JointDecision.mlmodelc/model.mil", size: 9723,
            sha256: "2cb084d7e0dc86ad3ddaa53a9631cdd5d97f19839218845b0e65ca065a4d1a5e"),
        File(
            path: "JointDecision.mlmodelc/weights/weight.bin", size: 12_642_764,
            sha256: "4e0e63d840032f7f07ddb1d64446051166281e5491bf22da8a945c41f6eedb3e"),
        File(
            path: "parakeet_vocab.json", size: 151_122,
            sha256: "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    static func url(for file: File) -> URL? {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")
    }
}
