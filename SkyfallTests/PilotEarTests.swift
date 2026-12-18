import AVFoundation
import XCTest
@testable import Skyfall

final class PilotEarTests: XCTestCase {
    /// `seconds` of sound this loud (an amplitude), from a fixed random sequence.
    private func noise(_ seconds: Double, _ loudness: Float, seed: UInt64 = 1) -> [Float] {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        return (0..<Int(seconds * Double(PilotSpeechGate.sampleRate))).map { _ in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return (Float(state % 20_001) / 10_000 - 1) * loudness
        }
    }

    private func listen(_ sound: [Float], to gate: inout PilotSpeechGate) -> [PilotSpeechGate.Event] {
        stride(from: 0, to: sound.count, by: 1600).flatMap { gate.hear(Array(sound[$0..<min($0 + 1600, sound.count)])) }
    }

    private func phrases(_ events: [PilotSpeechGate.Event]) -> [(samples: Int, voice: TimeInterval)] {
        var all: [(Int, TimeInterval)] = [], samples = 0
        for event in events {
            switch event {
            case .hushed, .resumed: break
            case .began(let before): samples = before.count
            case .sound(let more): samples += more.count
            case .ended(let voice): all.append((samples, voice))
            }
        }
        return all
    }

    func testAQuietRoomIsNeverListenedTo() {
        for loudness: Float in [0, 0.0005, 0.005, 0.03] {
            var gate = PilotSpeechGate()
            XCTAssertTrue(listen(noise(20, loudness), to: &gate).isEmpty, "\(loudness)")
        }
    }

    func testAPhraseIsPassedOnWholeSoonAfterItEnds() {
        var gate = PilotSpeechGate()
        let room = noise(1, 0.001), word = noise(0.35, 0.1, seed: 5)
        XCTAssertEqual(phrases(listen(room + word + noise(0.6, 0.001), to: &gate)).count, 0, "still waiting for more")
        let heard = phrases(listen(noise(0.4, 0.001), to: &gate))
        XCTAssertEqual(heard.count, 1, "a short word doesn't wait any longer than a long one")
        XCTAssertEqual(heard[0].voice, 0.35, accuracy: 0.1)
    }

    func testAPauseInsideASentenceDoesNotSplitIt() {
        var gate = PilotSpeechGate()
        let sound = noise(1, 0.001) + noise(0.5, 0.1) + noise(0.5, 0.001) + noise(0.5, 0.1) + noise(1, 0.001)
        XCTAssertEqual(phrases(listen(sound, to: &gate)).count, 1)
    }

    func testKeyPressesAreNotSpeech() {
        var gate = PilotSpeechGate()
        let typing = (0..<12).flatMap { noise(0.02, 0.1, seed: UInt64($0 + 2)) + noise(0.28, 0.001, seed: UInt64($0 + 40)) }
        XCTAssertTrue(listen(noise(1, 0.001) + typing, to: &gate).isEmpty)
    }

    func testANoiseThatStartsAndStaysIsLetGo() {
        var gate = PilotSpeechGate()
        let heard = phrases(listen(noise(1, 0.0005) + noise(40, 0.02), to: &gate))
        XCTAssertEqual(heard.count, 1, "a fan switched on counts once, then becomes part of the room")
        XCTAssertLessThan(heard[0].samples, 16 * PilotSpeechGate.sampleRate)
    }

    func testHoldingTheKeyDecidesWhatIsHeard() {
        var gate = PilotSpeechGate()
        gate.held = false
        XCTAssertTrue(listen(noise(1, 0.001) + noise(2, 0.2), to: &gate).isEmpty, "talk in the room is thrown away")
        gate.held = true
        XCTAssertEqual(phrases(listen(noise(0.5, 0.1) + noise(2, 0.001), to: &gate)).count, 0, "a long pause doesn't end it")
        gate.held = false
        XCTAssertEqual(phrases(listen(noise(0.1, 0.001), to: &gate)).count, 1, "letting go does")
    }

    @MainActor
    func testWordsOnlyOneEngineHeardAreNoise() {
        XCTAssertEqual(PilotVoice.agreed(live: "click by", exact: "Click buy."), "Click buy.")
        XCTAssertNil(PilotVoice.agreed(live: "", exact: "Yeah."))
        XCTAssertNil(PilotVoice.agreed(live: "no", exact: ""))
        XCTAssertEqual(PilotVoice.agreed(live: "no", exact: nil), "no", "Apple's engine alone decides when it's alone")
        XCTAssertNil(PilotVoice.agreed(live: "", exact: nil))
        XCTAssertEqual(PilotVoice.agreed(live: nil, exact: "Scroll down."), "Scroll down.", "one engine breaking must not leave Pilot deaf")
        XCTAssertNil(PilotVoice.agreed(live: nil, exact: nil))
    }

    @MainActor
    func testSpokenAddressesAreWrittenAsAddresses() {
        XCTAssertEqual(PilotVoice.writingAddresses(in: "Go to Example dot com.", heardAs: "Go to example.com"), "Go to Example.com.")
        XCTAssertEqual(PilotVoice.writingAddresses(in: "Open example dot com dot au in a new tab", heardAs: "open example.com.au in a new tab"), "Open example.com.au in a new tab")
        XCTAssertEqual(PilotVoice.writingAddresses(in: "Move the dot in a bit", heardAs: "move the dot in a bit"), "Move the dot in a bit")
        XCTAssertEqual(PilotVoice.writingAddresses(in: "Go to example dot com", heardAs: nil), "Go to example dot com")
    }

    /// What was said is looked at as soon as it goes quiet, and again if they go on after all.
    func testItSaysWhenItGoesQuietAndWhenTheyGoOn() {
        var gate = PilotSpeechGate()
        gate.pause = 0.5
        func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { sin(Float($0) * 0.2) * 0.3 } }
        func hush(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -0.001...0.001) } }
        var names: [String] = []
        for event in gate.hear(hush(1) + tone(0.6) + hush(0.3) + tone(0.6) + hush(1)) {
            switch event {
            case .began: names.append("began")
            case .sound: break
            case .hushed: names.append("hushed")
            case .resumed: names.append("resumed")
            case .ended: names.append("ended")
            }
        }
        XCTAssertEqual(names, ["began", "hushed", "resumed", "hushed", "ended"])
    }

    /// Pairs as both engines really wrote them down.
    @MainActor
    func testAChosenLanguageKeepsOutOtherOnes() throws {
        func apple(_ live: String, _ exact: String, _ code: String = "en") -> Bool { PilotLanguage.prefersApple(live, over: exact, code, names: ["Phi", "Excalidraw"]) }
        for (live, exact) in [("You have new one", "Nie jak niła"), ("Boss", "Nossa."), ("More", "Duby Mo.")] {
            XCTAssertTrue(apple(live, exact), exact)
            XCTAssertFalse(apple(live, exact, ""), "Auto stays as it was")
        }
        // Parakeet is the better one otherwise.
        for (live, exact) in [("Take a Bishop", "Take his bishop."), ("Updated drawing", "Update the drawing."), ("Bindings", "um like bindings."), ("Open excalibur draw", "Open Excalidraw."),
                              ("Let's go to 2040 8K", "Um let's go to twenty forty-eight game."), ("Scroll down", "Scroll down."),
                              // Both are proper words: what makes sense decides that, not a dictionary.
                              ("Newest", "New list"), ("Dictators", "Dictate this.")] {
            XCTAssertFalse(apple(live, exact), exact)
        }
    }

    @MainActor
    func testLanguagesToChooseFrom() async throws {
        let choices = await PilotLanguage.choices()
        XCTAssertTrue(choices.contains("en"))
        XCTAssertEqual(Set(choices).count, choices.count)
        XCTAssertEqual(PilotLanguage.locale("").identifier, Locale.current.identifier)
        XCTAssertEqual(PilotLanguage.locale("xx").identifier, "xx")

        // Older saved settings don't have it.
        XCTAssertEqual(try JSONDecoder().decode(PilotSettings.self, from: Data("{}".utf8)).language, "")
        var settings = PilotSettings()
        settings.language = "en"
        XCTAssertEqual(try JSONDecoder().decode(PilotSettings.self, from: JSONEncoder().encode(settings)).language, "en")
    }

    /// Saved clips through the whole voice path, engines included. Only runs when pointed at them:
    /// `TEST_RUNNER_PILOT_CLIPS=<folder of 16 kHz mono files, with list.json: [{file, words}]>`.
    @MainActor
    func testRealSpeechEnginesOnSavedClips() async throws {
        guard let path = ProcessInfo.processInfo.environment["PILOT_CLIPS"] else { throw XCTSkip("needs saved clips") }
        struct Clip: Decodable { var file: String; var words: String }
        let folder = URL(fileURLWithPath: path)
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: folder.appendingPathComponent("list.json")))
        XCTAssertTrue(ParakeetModelStore.shared.isInstalled, "copy Skyfall's Parakeet folder into the tests' own data folder (LUMEN_DATA_DIR in project.yml) first")
        let voice = PilotVoice()
        var heard: [(String, PilotSpeechTiming?)] = [], notes: [String] = [], firstWords = 0
        var ready = false
        voice.onHeard = { heard.append(($0, $1)) }
        voice.onPartial = { if !$0.isEmpty { firstWords += 1 } }
        voice.onDiagnostic = { notes.append($0); if $0.hasPrefix("Parakeet") { ready = true } }
        voice.onStopped = { notes.append("STOPPED: " + $0) }
        // With a key, the real Jev says whether each sentence is over, as it does in the app.
        if let path = ProcessInfo.processInfo.environment["JEV_KEY_FILE"], let key = try? String(contentsOfFile: path, encoding: .utf8) {
            let jev = PilotJev(client: PilotJevClient(apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines)), desk: FakeDesk())
            voice.pause = 0.5
            voice.sentence.judge = { try await jev.heard($0, .init(orMaybe: $1)) }
            voice.sentence.note = { notes.append($0) }
        }
        voice.begin()
        let began = ContinuousClock.now
        // The first load in an app compiles the model, which takes about half a minute.
        while !ready, ContinuousClock.now - began < .seconds(120) { try await Task.sleep(for: .milliseconds(50)) }
        var lines = ["engines ready after \((ContinuousClock.now - began).milliseconds) ms: \(notes)"], right = 0, invented = 0, delays: [Double] = []
        /// As the microphone would: a tenth of a second at a time, in real time.
        func play(_ samples: [Float]) async throws {
            var due = ContinuousClock.now
            for start in stride(from: 0, to: samples.count, by: 1600) {
                voice.hear(Array(samples[start..<min(start + 1600, samples.count)]))
                due += .milliseconds(100)
                try await Task.sleep(until: due, clock: .continuous)
            }
        }
        try await play(noise(1, 0.001))
        for clip in clips {
            let file = try AVAudioFile(forReading: folder.appendingPathComponent(clip.file), commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            XCTAssertEqual(file.processingFormat.sampleRate, Double(PilotSpeechGate.sampleRate))
            let before = heard.count
            try await play(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))) + noise(1.6, 0.001))
            let got = heard[before...]
            let same = PilotEchoFilter.words(got.map(\.0).joined(separator: " ")) == PilotEchoFilter.words(clip.words)
            if clip.words.isEmpty { invented += got.count } else { right += same ? 1 : 0 }
            delays += got.compactMap { $0.1?.delay }
            lines.append("\(same ? "ok " : "NO ") “\(clip.words)” → \(got.map { "“\($0.0)” " + String(format: "%.2f s", $0.1?.delay ?? 0) })")
            try lines.joined(separator: "\n").write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
        }
        voice.stop()
        delays.sort()
        let spoken = clips.filter { !$0.words.isEmpty }.count
        lines.append("right \(right) of \(spoken); words invented from \(clips.count - spoken) noises: \(invented); live updates \(firstWords)")
        if !delays.isEmpty { lines.append(String(format: "passed on after the last word: median %.2f s, slowest %.2f s", delays[delays.count / 2], delays.last!)) }
        lines += notes
        try lines.joined(separator: "\n").write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
        XCTAssertTrue(ready)
        XCTAssertEqual(invented, 0)
        XCTAssertGreaterThan(right * 10, spoken * 7)
    }

    func testListeningChoiceSurvivesSavingAndOldSettingsStillLoad() throws {
        for choice in PilotListening.allCases {
            var settings = PilotSettings()
            settings.listening = choice
            XCTAssertEqual(try JSONDecoder().decode(PilotSettings.self, from: JSONEncoder().encode(settings)).listening, choice)
        }
        XCTAssertEqual(try JSONDecoder().decode(PilotSettings.self, from: Data(#"{"alwaysListen":false}"#.utf8)).listening, .onRequest)
        XCTAssertEqual(try JSONDecoder().decode(PilotSettings.self, from: Data("{}".utf8)).listening, .always)
    }

    func testParakeetCutsLongSoundAtAPauseAndSpellsTokens() {
        let sound = noise(12, 0.1) + noise(0.4, 0) + noise(8, 0.1)
        let ranges = ParakeetWindows.ranges(for: sound)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertTrue((192_000...198_400).contains(ranges[0].upperBound))
        XCTAssertEqual(ParakeetVocabulary.text(from: [1, 2, 3, 4], vocabulary: [1: "\u{2581}scr", 2: "oll", 3: "\u{2581}down", 4: "<pad>"]), "scroll down")
        // Two tokens, the second covering three frames, then blanks.
        var said: [Int] = []
        let tokens = TDTGreedyDecoder.decode(frameCount: 6, joint: { [TDTDecision(token: 7, duration: 1), TDTDecision(token: 9, duration: 3)].dropFirst($0).first ?? TDTDecision(token: ParakeetAudio.blankToken, duration: 1) }, accept: { said.append($0) })
        XCTAssertEqual(tokens, [7, 9])
        XCTAssertEqual(said, tokens)
    }
}
