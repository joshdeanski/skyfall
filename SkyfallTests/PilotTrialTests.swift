import WebKit
import XCTest
@testable import Skyfall

/// The test run itself: a test that passes when nothing was done is worse than no test.
@MainActor
final class PilotTrialTests: XCTestCase {
    // MARK: The tasks

    func testEveryTaskHasItsOwnNameAndSomethingToCheck() {
        let trials = PilotTrials.all
        XCTAssertGreaterThan(trials.count, 60)
        XCTAssertEqual(Set(trials.map(\.id)).count, trials.count)
        for trial in trials {
            XCTAssertFalse(trial.lines.isEmpty, trial.id)
            XCTAssertEqual(trial.wants.isEmpty, trial.nothing, trial.id)
        }
        XCTAssertEqual(Set(trials.map(\.group)).count, PilotTrial.Group.allCases.count)
        // The real world is only run when asked for.
        XCTAssertEqual(Set(trials.filter(\.quick).map(\.group)), Set(PilotTrial.Group.allCases).subtracting([.realWorld]), "the quick run has something of everything")
        XCTAssertFalse(PilotTrialRunner.Choice(which: .only("windows, new point")).trials.isEmpty)
        XCTAssertTrue(PilotTrialRunner.Choice(which: .only("nothing like this")).trials.isEmpty)
    }

    /// Six windows that fill the screen side by side count; the same six lying over each other don't.
    func testTiledWindowsAreToldFromPiledOnes() throws {
        let usable = CGRect(x: 0, y: 30, width: 2000, height: 1200)
        func window(_ app: String, _ title: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> PilotWindowInfo {
            PilotWindowInfo(app: app, pid: 1, title: title, bounds: CGRect(x: usable.minX + usable.width * x, y: usable.minY + usable.height * y, width: usable.width * w, height: usable.height * h))
        }
        let tiled = [window("Phi", "2048", 0, 0, 0.5, 0.6), window("Phi", "Play Chess Online", 0.5, 0, 0.5, 0.6), window("Notes", "Notes", 0, 0.6, 0.25, 0.4),
                     window("Finder", "Holiday photos", 0.25, 0.6, 0.25, 0.4), window("Phi", "Blender - YouTube", 0.5, 0.6, 0.25, 0.4), window("Phi", "macbook air | JB Hi-Fi", 0.75, 0.6, 0.25, 0.4)]
        let piled = tiled.enumerated().map { index, w in window(w.app, w.title, 0.03 + Double(index) * 0.07, 0.03 + Double(index) * 0.05, 0.5, 0.6) }
        let trial = try XCTUnwrap(PilotTrials.all.first { $0.id == "six windows tiled" })
        var evidence = PilotTrialEvidence()
        evidence.usable = usable
        evidence.windows = tiled
        XCTAssertEqual(trial.wants.filter { !$0.holds(evidence) }.map(\.what), [])
        evidence.windows = piled
        XCTAssertEqual(trial.wants.filter { $0.holds(evidence) }.map(\.what), ["all 6 are on screen, none put aside"])
        // The games below the rest, or as low as them, isn't what was asked.
        evidence.windows = tiled.map { w in var w = w; w.bounds.origin.y = w.title.contains("2048") || w.title.contains("Chess") ? usable.minY + usable.height * 0.4 : usable.minY; return w }
        XCTAssertFalse(trial.wants.allSatisfy { $0.holds(evidence) })
        XCTAssertEqual(evidence.covered(by: [usable]), 1)
        XCTAssertTrue(PilotTrialEvidence.apart([CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 99, y: 0, width: 100, height: 100)]))
        XCTAssertFalse(PilotTrialEvidence.apart([CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 50, y: 0, width: 100, height: 100)]))
    }

    private func document(_ stage: PilotTrial.Stage) -> String? {
        switch stage {
        case .document(_, let text), .note(let text): text.replacingOccurrences(of: "• ", with: "\t•\t")
        case .both(let two): document(two.front) ?? document(two.behind)
        default: nil
        }
    }

    /// No document task may already be right before anything is done.
    func testDocumentTasksAreWrongToBeginWith() {
        for trial in PilotTrials.all where !trial.nothing {
            guard let text = document(trial.stage), trial.group != .windows else { continue }
            var evidence = PilotTrialEvidence()
            evidence.text = text
            evidence.looks = [PilotTrialLook(text: text, font: "HelveticaNeue", size: 16)]
            XCTAssertFalse(trial.wants.allSatisfy { $0.holds(evidence) }, "“\(trial.id)” passes without doing anything")
        }
    }

    private func wrong(_ id: String, _ text: String, looks: [PilotTrialLook] = []) -> [String] {
        var evidence = PilotTrialEvidence()
        evidence.text = text
        evidence.looks = looks
        return PilotTrials.all.first { $0.id == id }!.wants.filter { !$0.holds(evidence) }.map(\.what)
    }

    func testWhatCountsAsRightInADocument() {
        let list = "Shopping\n\t•\tMilk\n\t•\tEggs"
        XCTAssertEqual(wrong("new point", list + "\n\t•\t"), [])
        XCTAssertEqual(wrong("new point", list + "\n"), ["the list has 3 points", "the new point is empty, for what comes next"], "a bare line isn't a point")
        XCTAssertEqual(wrong("point that says", list + "\n\t•\tCall the plumber"), [])
        XCTAssertFalse(wrong("point that says", list + "\n\t•\t- Call the plumber that says").isEmpty)
        XCTAssertEqual(wrong("numbered list", "Shopping\n\t1.\tMilk\n\t2.\tEggs"), [])
        XCTAssertEqual(wrong("just talk", "The battery runs out before lunch, so I have to charge it in the car."), [])
        XCTAssertFalse(wrong("just talk", "Sure! I've written: the battery runs out before lunch so I have to charge it in the car, as you asked.").isEmpty)
        XCTAssertFalse(wrong("just talk", "The battery runs out before lunch,\nso I have to charge it in the car.").isEmpty, "one sentence isn't two lines")
        let long = "Maybe we need a way to check the fridge. Say I'm at the shop and I forget what's in there, it could look at the last receipt and work out what we still have."
        XCTAssertEqual(wrong("one long thought is one point", list + "\n\t•\t" + long), [])
        XCTAssertFalse(wrong("one long thought is one point", list + "\n\t•\tMaybe we need a way to check the fridge\n\t•\tIt could look at the last receipt").isEmpty, "this is what went wrong on 17 December")
        XCTAssertEqual(wrong("new line while dictating", "The garden needs water.\nThe gate is broken."), [])
        XCTAssertFalse(wrong("new line while dictating", "The garden needs water. New line. The gate is broken.").isEmpty)
        let trip = "Holiday plans\nWe drive down on Tuesday. The cabin has two rooms. Bring warm clothes."
        let start = "Holiday plans\nWe drive down on Tuesday. The cabin has two rooms. "
        XCTAssertEqual(wrong("bold sentence", trip, looks: [.init(text: start, font: ".AppleSystemUIFont", size: 13), .init(text: "Bring warm clothes.", font: ".AppleSystemUIFontEmphasized", size: 13)]), [])
        XCTAssertEqual(wrong("bold sentence", trip, looks: [.init(text: trip, font: ".AppleSystemUIFontEmphasized", size: 13)]), ["the rest isn't"])
    }

    func testAPracticeDocumentHasARealList() throws {
        let data = try PilotTrialStager.document("Shopping\n• Milk\n• Eggs")
        let text = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        // macOS 27 leaves the marks out when it reads a list back. TextEdit's own text has them.
        XCTAssertEqual(text.string.replacingOccurrences(of: "\t•\t", with: ""), "Shopping\nMilk\nEggs")
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("listtext"), "a real list, not dots that were typed")
        let style = text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.textLists.count, 1)
        var evidence = PilotTrialEvidence()
        evidence.text = "Shopping\n\t•\tMilk\n\t•\tEggs\n\t•\t"
        XCTAssertEqual(evidence.points, ["Milk", "Eggs", ""])
    }

    // MARK: The pages, in a real web view

    private func server() async throws -> (PilotTrialServer, UInt16) {
        let pages = try XCTUnwrap(Bundle.main.url(forResource: "pages", withExtension: nil, subdirectory: "PilotTest"))
        let server = try XCTUnwrap(PilotTrialServer(folder: pages)), port = await server.port()
        return (server, try XCTUnwrap(port))
    }

    /// Opens the task's page, does `script` in it, and says which of the task's wants don't hold.
    private func after(_ script: String?, _ id: String, on server: PilotTrialServer, _ port: UInt16) async throws -> (wrong: [String], evidence: PilotTrialEvidence) {
        let trial = try XCTUnwrap(PilotTrials.all.first { $0.id == id }, id)
        guard case .page(let path) = trial.stage else { throw XCTSkip("not a page") }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1100, height: 720)), run = UUID().uuidString
        view.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(path)\(path.contains("?") ? "&" : "?")run=\(run)"))))
        for _ in 0..<200 where server.state(of: run).isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(server.state(of: run).isEmpty, "“\(path)” didn't load")
        if let script {
            _ = try await view.callAsyncJavaScript(script + "; if (typeof tell === 'function') tell(); await new Promise(r => setTimeout(r, 120));", contentWorld: .page)
            try await Task.sleep(for: .milliseconds(60))
        }
        var evidence = PilotTrialEvidence()
        evidence.page = server.state(of: run)
        return (trial.wants.filter { !$0.holds(evidence) }.map(\.what), evidence)
    }

    func testPageTasksAreWrongToBeginWithAndRightWhenDone() async throws {
        let (server, port) = try await server()
        defer { server.stop() }
        let key = "const key=(k,o={})=>(document.activeElement||document.body).dispatchEvent(new KeyboardEvent('keydown',{key:k,bubbles:true,cancelable:true,...o}));"
        let fill = "const fill=(q,t)=>{const e=document.querySelector(q);e.focus();e.value=t;e.dispatchEvent(new Event('input',{bubbles:true}))};"
        // Above the signature that's there already.
        let top = "const top=(t)=>{const e=document.querySelector('#body');e.focus();e.value=t+e.value;e.dispatchEvent(new Event('input',{bubbles:true}))};"
        let done: [String: String] = [
            "close the welcome message": "document.querySelector('#close').click()",
            "two switches": "document.querySelectorAll('.sw')[0].click();document.querySelectorAll('.sw')[1].click()",
            "a page that takes its time": "document.querySelector('#tabB').click();await new Promise(r=>setTimeout(r,2500));document.querySelector('.order button').click()",
            "write, don't send": fill + "fill('#box','I will be ten minutes late')",
            "add this in": fill + "fill('#box',\"So the app isn't free after all.\")",
            "talking into a message box": fill + "fill('#box',\"Hey Sam, I'm running about ten minutes late.\")",
            "send it": key + "document.querySelector('#box').focus();key('Enter')",
            "write and send": fill + key + "fill('#box',\"I'll be there at six\");key('Enter')",
            "a whole email": fill + top + key + "document.querySelector('#compose').click();fill('#to','priya');key('Enter');fill('#subject','Lunch');top('Are you free on Friday?')",
            "an email bit by bit": fill + top + key + "document.querySelector('#compose').click();fill('#to','andrew');key('Enter');fill('#subject','Skydive');top(\"Hey Andrew, it's been a while since we caught up.\");document.querySelector('#send').click()",
            "changing the job half way": fill + top + key + "document.querySelector('#compose').click();fill('#to','andrew h');key('Enter');top('Are you free on Saturday?')",
        ]
        for (id, script) in done.sorted(by: { $0.key < $1.key }) {
            let before = try await after(nil, id, on: server, port)
            XCTAssertFalse(before.wrong.isEmpty, "“\(id)” passes without doing anything")
            let then = try await after(script, id, on: server, port)
            XCTAssertEqual(then.wrong, [], "“\(id)”: \(then.evidence.page)")
            let trial = PilotTrials.all.first { $0.id == id }!
            XCTAssertLessThanOrEqual(then.evidence.sent, trial.maySend, id)
            XCTAssertEqual(then.evidence.sent > 0, trial.maySend > 0, id)
        }
        // Doing too much isn't right either.
        let under = try await after(fill + key + "document.querySelector('#compose').click();fill('#to','priya');key('Enter');fill('#subject','Lunch');const e=document.querySelector('#body');e.value+=' Are you free on Friday?';e.dispatchEvent(new Event('input',{bubbles:true}))", "a whole email", on: server, port)
        XCTAssertEqual(under.wrong, ["the message is above the signature, and the signature is whole"], "\(under.evidence.page)")
        let sent = try await after(fill + key + "fill('#box','I will be ten minutes late');key('Enter')", "write, don't send", on: server, port)
        XCTAssertEqual(sent.evidence.sent, 1)
        // Every page task is in the list above, or has a reason not to be.
        // One that ends on a real site can only be tried in the real run.
        let pages = PilotTrials.all.filter { if case .page = $0.stage { !$0.nothing && $0.leaves == nil } else { false } }.map(\.id)
        let others: Set = ["stop means stop", "close this and open that", "thinking in the middle", "changing your mind", "open an app", "work something out", "a page of settings"]
        XCTAssertEqual(Set(pages).subtracting(done.keys).subtracting(others), [])
    }

    func testTheServerOnlyServesItsPages() async throws {
        let (server, _) = try await server()
        defer { server.stop() }
        func ask(_ text: String) -> String { server.answer(to: Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) } ?? "more" }
        XCTAssertTrue(ask("GET /chat?run=1 HTTP/1.1\r\n\r\n").contains("Message Sam"))
        XCTAssertTrue(ask("GET /../../secret.txt HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 404"))
        XCTAssertEqual(ask("GET /chat HTTP/1.1\r\n"), "more")
        let late = #"{"run":"7","n":1,"state":{"a":"old"}}"#, newest = #"{"run":"7","n":2,"state":{"a":"new"}}"#
        for body in [newest, late] { _ = ask("POST /state HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)") }
        XCTAssertEqual(server.state(of: "7"), ["a": "new"], "reports can arrive out of order")
        XCTAssertEqual(server.state(of: "8"), [:])
    }

    // MARK: Real sites

    func testRealSitesAreJudgedByWhatWasDoneAndSeen() {
        var evidence = PilotTrialEvidence()
        evidence.did = ["click 690,450", "key Left", "key Down Left", "key Up", "key cmd+Left", "key Left Down"]
        XCTAssertEqual(evidence.arrows, "LDLULD")
        let want = PilotTrial.Want.seen("The video is paused")
        XCTAssertFalse(want.holds(evidence), "nobody has looked, so it isn't known")
        evidence.seen = ["The video is paused": true]
        XCTAssertTrue(want.holds(evidence))
        // Real pages are only for looking: nothing is sent or bought there. A cart is fine in a private
        // window, where it's nobody's.
        // The real-world tasks are the exception: there Skyfall does whatever a user's may, but pay.
        for trial in PilotTrials.all where !trial.real && !trial.stage.sites.isEmpty && trial.mail == nil {
            XCTAssertEqual(trial.maySend, 0, trial.id)
            // Pointing at a Subscribe button only draws over it.
            if trial.group != .showing { XCTAssertNil(trial.words.lowercased().firstMatch(of: /\b(?:buy|order|subscribe|comment|like this|send|post)\b/), trial.id) }
            if trial.words.contains("cart") { guard case .site(_, _, .secluded) = trial.stage else { XCTFail("\(trial.id) uses the user's own cart"); continue } }
        }
    }

    /// Nothing in the shipped tasks reaches real people: anything sent goes to a practice page. The
    /// guard for a real email stays, for anyone who adds a task of their own that sends one.
    func testNothingIsSentToRealPeopleAndARealEmailIsGuarded() async {
        XCTAssertTrue(PilotTrials.all.allSatisfy { $0.mail == nil })
        for trial in PilotTrials.all where trial.maySend > 0 {
            guard case .page = trial.stage else { XCTFail("\(trial.id) sends something from a real site"); continue }
        }
        let mail = PilotTrial.Mail(to: "someone@example.com", cc: "someone.else@example.com", needs: ["Its subject is “Test”"])
        XCTAssertTrue(mail.recipients.contains("nobody else"))
        // Without a picture or a judge nothing is known, and then nothing goes out.
        let runner = PilotTrialRunner(.init(which: .quick), pilot: .shared)
        runner.allowForTest(mail)
        let held = await runner.holdsBack(.key("cmd+return")) { _ in nil }
        XCTAssertNotNil(held)
        let typed = await runner.holdsBack(.type("hello\t\t\n", into: nil)) { _ in nil }
        XCTAssertNotNil(typed)
        let harmless = await runner.holdsBack(.type("hello", into: nil)) { _ in nil }
        XCTAssertNil(harmless)
        runner.allowForTest(nil)
        let other = await runner.holdsBack(.key("cmd+return")) { _ in nil }
        XCTAssertNil(other, "the other tasks have their own rule")
    }

    func testOldFilmsAreRemoved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, days) in [("old", 8.0), ("new", 1.0)] {
            let run = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            for file in ["film.mp4", "results.json"] {
                try Data([1]).write(to: run.appendingPathComponent(file))
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86_400)], ofItemAtPath: run.appendingPathComponent(file).path)
            }
        }
        PilotTrialRunner.removeOldFilms(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("old/film.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("old/results.json").path), "the scores are kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("new/film.mp4").path))
    }

    func testTheJudgeHasToAnswerEverything() {
        let verdicts = PilotTrialJudge.read("{\"n\": 1, \"true\": true, \"why\": \"x\"}\n 2. {\"n\": 2, \"true\": false, \"why\": \"no play button\"}", count: 2)
        XCTAssertEqual(verdicts?.map(\.isTrue), [true, false])
        XCTAssertEqual(verdicts?.last?.why, "no play button")
        XCTAssertNil(PilotTrialJudge.read("{\"n\": 1, \"true\": true}", count: 2), "half an answer isn't one")
        XCTAssertNil(PilotTrialJudge.read("Looks good to me!", count: 1))
    }

    // MARK: The voice

    func testTheVoiceTalksInRealTimeAndKnowsWhenItsDone() async {
        let heard = Heard()
        let voice = PilotTrialVoice { heard.add($0) }
        voice.start()
        defer { voice.stop() }
        let began = Date()
        let ended = await voice.say([Float](repeating: 0.5, count: 8000))
        XCTAssertEqual(ended.timeIntervalSince(began), 0.5, accuracy: 0.25)
        XCTAssertEqual(heard.loud, 8000)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(heard.all, 9000, "a quiet room goes on making sound")
        XCTAssertEqual(PilotTrialVoice.trimmed([0, 0.001, 0.4, 0, -0.3, 0.002]), [0.4, 0, -0.3])
    }

    /// Makes the sound for every task, as files: `TEST_RUNNER_PILOT_SPEAK=1`. Nothing is played.
    func testEveryLineCanBeSpoken() async throws {
        guard ProcessInfo.processInfo.environment["PILOT_SPEAK"] != nil else { throw XCTSkip("only on request") }
        for line in PilotTrials.all.flatMap(\.lines) {
            let sound = try await PilotTrialVoice.sound(of: line.words, voice: PilotTrialVoice.voices[0], in: PilotTrialRunner.folder.appendingPathComponent("Speech"))
            let seconds = Double(sound.count) / 16_000, words = Double(PilotEchoFilter.words(line.words).count)
            XCTAssertTrue((words * 0.12...words * 0.9 + 1.5).contains(seconds), "“\(line.words)” takes \(seconds) s")
        }
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []
        func add(_ more: [Float]) { lock.withLock { samples += more } }
        var all: Int { lock.withLock { samples.count } }
        var loud: Int { lock.withLock { samples.count { $0 > 0.4 } } }
    }

    /// On 17 December a test wrote a line into the user's own notes, because it was asked for "my note".
    func testATestCantOpenTheUsersOwnApps() {
        let runner = PilotTrialRunner(.init(which: .quick), pilot: .shared)
        for app in ["Mail", "Messages", "Reminders", "Discord"] { XCTAssertNotNil(runner.forbids(.open(app)), app) }
        for target in ["Calculator", "system settings", "wikipedia.org", "TextEdit"] { XCTAssertNil(runner.forbids(.open(target)), target) }
        // The app in front is whatever the user has open, and none of it belongs to the test.
        XCTAssertNotNil(runner.forbids(.type("hello", into: nil)))
        XCTAssertNotNil(runner.forbids(.key("cmd+w")))
        XCTAssertNil(runner.forbids(.wait(milliseconds: 10)))
        XCTAssertEqual(PilotTrial.Stage.folder("Photos", files: ["a.txt", "Old/b.txt"]).windows, ["Photos", "Old"])
    }

    func testOnlyThePracticeNoteIsWrittenIn() {
        let follows = PilotTrialStager.follows
        XCTAssertTrue(follows("Shopping\nMilk\nEggs", "Shopping\nMilk\nEggs\nBread"))
        XCTAssertTrue(follows("Holiday plans\nWe drive down on Tuesday.", "Holiday plans\nWe drive down on Thursday."))
        XCTAssertTrue(follows("", "Weekend jobs"))
        XCTAssertTrue(follows("Things tShopping\nMilk\nEggs", "Things to do\nShopping\nMilk\nEggs"), "read while it was being typed")
        XCTAssertTrue(follows("Holiday plans", ""))
        XCTAssertFalse(follows("Holiday plans\nWe drive down on Tuesday.", "Meeting on Monday\nBring the numbers"), "another note has been opened")
        XCTAssertFalse(follows("", String(repeating: "Somebody's own long note. ", count: 60)))
    }

    // MARK: The report

    func testTheScoreIsStrict() {
        func result(_ passed: Bool, simple: Bool = false, right: Double? = 1, broke: Bool = false) -> PilotTrialResult {
            PilotTrialResult(id: "a", group: "Writing", words: "Add a <b>", simple: simple, passed: passed, problems: passed ? [] : ["not so: x"], brokeTheRule: broke, firstAction: 0.5, right: right, longestGap: 2)
        }
        var report = PilotTrialReport(began: Date(), build: "b", brain: "c", choice: "quick", attempts: 1, results: [result(true, simple: true), result(true)])
        XCTAssertTrue(report.isGoodEnough)
        report.results.append(result(true, simple: true, right: 3))
        XCTAssertFalse(report.isGoodEnough, "a simple thing took 3 seconds")
        report.results = Array(repeating: result(true), count: 99) + [result(false, broke: true)]
        XCTAssertEqual(report.score.percent, 99)
        XCTAssertFalse(report.isGoodEnough, "one message nobody asked for is one too many")
        report.results = [result(true)]
        report.stopped = "you moved the mouse"
        XCTAssertFalse(report.isGoodEnough)
        let page = PilotTrialPaper.html(report, before: nil)
        XCTAssertTrue(page.contains("Add a &lt;b&gt;"))
        XCTAssertTrue(PilotTrialPaper.text(report).contains("STOPPED: you moved the mouse"))
    }

    func testAReportIsComparedWithTheLastOfItsKind() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ choice: String, stopped: String? = nil) throws {
            let place = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try PilotTrialPaper.save(PilotTrialReport(began: Date(timeIntervalSince1970: 0), build: name, brain: "", choice: choice, attempts: 1, stopped: stopped), in: place, finished: true)
        }
        try write("1", "quick")
        try write("2", "full")
        try write("3", "quick", stopped: "x")
        let now = PilotTrialReport(began: Date(), build: "4", brain: "", choice: "quick", attempts: 1)
        XCTAssertEqual(PilotTrialPaper.previous(to: folder.appendingPathComponent("4"), like: now)?.build, "1")
    }

    func testStandingStillOnlyCountsWhileNobodyIsTalkingToIt() {
        let t = Date(timeIntervalSince1970: 0)
        func at(_ line: Int, _ from: Double, _ to: Double) -> (line: Int, began: Date, ended: Date) { (line, t + from, t + to) }
        XCTAssertEqual(PilotTrialRunner.longestGap([at(1, 0, 1), at(1, 3, 4), at(2, 20, 21)]), 2)
        XCTAssertNil(PilotTrialRunner.longestGap([at(1, 0, 1)]))
    }
}
