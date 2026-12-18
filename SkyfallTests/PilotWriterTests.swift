import XCTest
@testable import Skyfall

/// Working on text directly.
@MainActor
final class PilotWriterTests: XCTestCase {
    /// A field that behaves as text fields on the Mac do, lists included.
    struct Page {
        var field = PilotField()
        var bold: [String] = []
        var asked: [String] = []
        private var undo: [PilotField] = []

        init(_ text: String) {
            field.app = "Editor"
            field.text = text
            field.selection = NSRange(location: (text as NSString).length, length: 0)
        }

        private mutating func put(_ new: String) {
            let text = NSMutableString(string: field.text)
            text.replaceCharacters(in: field.selection, with: new)
            field.text = text as String
            field.selection = NSRange(location: field.selection.location + (new as NSString).length, length: 0)
        }

        mutating func type(_ words: String) {
            undo.append(field)
            for piece in words.components(separatedBy: "\n").enumerated() {
                if piece.offset > 0 {
                    if let mark = PilotField.mark(of: field.line), field.selection.length == 0 {
                        if mark.isEmpty {
                            let length = (field.line as NSString).length
                            field.selection = NSRange(location: field.selection.location - length, length: length)
                            put("")
                        } else { put("\n" + mark.mark) }
                    } else { put("\n") }
                }
                put(piece.element)
            }
        }

        mutating func take(_ step: PilotTextStep) -> Bool {
            switch step {
            case .select, .cursor, .lines:
                guard let range = step.range(in: field) else { return false }
                field.selection = range
            case .join, .removeLine:
                guard let range = step.range(in: field) else { return false }
                field.selection = range
                if case .join = step { type(" ") } else { undo.append(field); put("") }
            case .type(let words): type(words)
            case .press(let keys):
                switch keys.lowercased() {
                case "backspace", "delete", "forwarddelete":
                    undo.append(field)
                    if field.selection.length == 0, field.selection.location > 0 { field.selection = NSRange(location: field.selection.location - 1, length: 1) }
                    put("")
                case "return", "enter": type("\n")
                case "cmd+z": if let last = undo.popLast() { field = last }
                case "cmd+a": field.selection = NSRange(location: 0, length: (field.text as NSString).length)
                case "cmd+b": bold.append(field.selected)
                default: asked.append(keys)
                }
            case .menu(let path):
                if path.last?.lowercased() == "bold" { bold.append(field.selected) } else { asked.append(path.joined(separator: " > ")) }
            case .other, .finished: return false
            }
            return true
        }
    }

    // MARK: Cleaning speech

    func testSpeechIsCleanedWithoutAModel() {
        let cases = [
            "The battery runs out before lunch.": "The battery runs out before lunch.",
            "Um, so the, the colour should be, uh, dark blue.": "So the colour should be dark blue.",
            "It's blue, um.": "It's blue.",
            "I think that that is right.": "I think that that is right.",
            "We went there. There it was.": "We went there. There it was.",
            "Um": ""
        ]
        for (said, wanted) in cases { XCTAssertEqual(PilotWriter.clean(said), wanted, said) }
        for said in ["On Tuesday, no wait, on Wednesday.", "It's red. I mean blue.", "Call Sam, scratch that, call Priya."] { XCTAssertNil(PilotWriter.clean(said), said) }
        XCTAssertNotNil(PilotWriter.clean("There is no waiting room."))
    }

    func testWhatIsSaidGoesWhereTheCursorIs() {
        func entry(_ words: String, _ text: String, newLine: Bool = false) -> String { PilotWriter.entry(words, in: Page(text).field, newLine: newLine) }
        XCTAssertEqual(entry("And red.", "It's blue."), " And red.")
        XCTAssertEqual(entry("And red.", "It's blue.\n"), "And red.")
        XCTAssertEqual(entry("Bread", "Shopping\n\t•\tMilk\n\t•\t"), "Bread", "an empty point is waiting for it")
        XCTAssertEqual(entry("Bread", "Shopping\n\t•\tMilk\n\t•\t", newLine: true), "Bread")
        XCTAssertEqual(entry("Bread", "Shopping\n\t•\tMilk", newLine: true), "\nBread")
        XCTAssertEqual(entry("bread", "\t•\tMilk and"), " bread")
        XCTAssertEqual(entry("Hi", ""), "Hi")
    }

    /// As Notes tells it (17 December 2026): no marks in the text, and an empty line after the list.
    func testAListWhoseMarksAreOnlyDrawn() {
        var field = PilotField(app: "Notes", text: "Shopping\nMilk\nEggs\n", selection: NSRange(location: 18, length: 0))
        field.drawnMarks = [9: "•", 14: "•"]
        XCTAssertEqual(field.end, 18, "not on the empty line nobody wrote")
        XCTAssertEqual(field.lineMark, "•")
        XCTAssertFalse(field.lineIsEmpty)
        XCTAssertEqual(field.shownBefore, "Shopping\n• Milk\n• Eggs")
        let question = PilotWriter.question("add bread", orMaybe: nil, field: field, menus: "", earlier: [])
        XCTAssertTrue(question.contains("Shopping\n• Milk\n• Eggs⟦⟧\n</text>"), question)
        XCTAssertTrue(question.contains("only draws the marks"))
        XCTAssertEqual(PilotTextStep.cursor(.end).range(in: field), NSRange(location: 18, length: 0))
        XCTAssertEqual(PilotTextStep.select("\n• Eggs", nth: 1).range(in: field), NSRange(location: 13, length: 5), "even if the model takes the mark along")
        XCTAssertEqual(PilotTextStep.cursor(.after("• Milk")).range(in: field), NSRange(location: 13, length: 0))
        field.selection.location = 19
        XCTAssertTrue(field.isJustUnderList)
        field.text = "Shopping\nMilk\nEggs\n\n"
        field.drawnMarks[19] = "•"
        XCTAssertTrue(field.lineIsEmpty)
        XCTAssertEqual(field.lineMark, "•")
        XCTAssertEqual(field.end, 19, "on the empty point that's waiting")
        XCTAssertEqual(PilotWriter.entry("Bread", in: field, newLine: true), "Bread")
        field.text = "Trip\nOne. Two.\n"
        field.drawnMarks = [:]
        XCTAssertEqual(field.end, 15, "without a list, an empty line is one somebody made")
    }

    func testASentenceThatAPauseCutInTwoIsJoined() {
        XCTAssertEqual(PilotWriter.rest("Say I'm at the shop."), "say I'm at the shop.")
        XCTAssertEqual(PilotWriter.rest("I'm in the browser."), "I'm in the browser.")
        XCTAssertEqual(PilotWriter.rest("HTML is fine."), "HTML is fine.")
        XCTAssertEqual(PilotWriter.rest("Perth is warm."), "Perth is warm.")
        XCTAssertEqual(PilotScribe.withoutRepeating("Maybe we need a way to check the fridge. If I'm at the shop", after: "Shopping\n• Maybe we need a way to check the fridge.", said: "Say I'm at the shop"), "If I'm at the shop")
        XCTAssertEqual(PilotScribe.withoutRepeating("The garden needs water", after: "The garden is big", said: "The garden needs water"), "The garden needs water")
    }

    // MARK: Steps

    func testStepsAreReadAndDone() {
        XCTAssertEqual(PilotTextStep.read(#"{"select": "Tuesday"}"#), .select("Tuesday", nth: 1))
        XCTAssertEqual(PilotTextStep.read(#"{"select": "a", "nth": -1}"#), .select("a", nth: -1))
        XCTAssertEqual(PilotTextStep.read(#" {"type": "x\ny"} "#), .type("x\ny"))
        XCTAssertEqual(PilotTextStep.read(#"{"after": "x"}"#), .cursor(.after("x")))
        XCTAssertEqual(PilotTextStep.read(#"{"other": true}"#), .other)
        XCTAssertNil(PilotTextStep.read("Here are the steps:"))
        XCTAssertNil(PilotTextStep.read("```json"))

        var page = Page("Plans\nWe drive on Tuesday. Bring clothes.")
        for line in [#"{"select": "Tuesday"}"#, #"{"type": "Thursday"}"#, #"{"select": " Bring clothes."}"#, #"{"press": "backspace"}"#] { XCTAssertTrue(page.take(PilotTextStep.read(line)!)) }
        XCTAssertEqual(page.field.text, "Plans\nWe drive on Thursday.")
        XCTAssertFalse(page.take(.select("nowhere", nth: 1)))

        page = Page("Shopping\n\t•\tMilk\n\t•\tEggs")
        XCTAssertTrue(page.take(.cursor(.end)))
        XCTAssertTrue(page.take(.type("\nBread")))
        XCTAssertEqual(page.field.text, "Shopping\n\t•\tMilk\n\t•\tEggs\n\t•\tBread")
        XCTAssertEqual(PilotTextStep.find("\n• Milk", in: page.field.text), NSRange(location: 8, length: 8), "spaces for tabs is close enough")
        XCTAssertNil(PilotTextStep.find("Milk", nth: 2, in: page.field.text))
        XCTAssertEqual(PilotTextStep.find("•", nth: -1, in: "• a\n• b")?.location, 4)
    }

    func testJoiningAndTakingOutLines() {
        var page = Page("Feedback\n\t•\tThe screen is bright\n\t•\tThe fan is loud\n\t•\tand it gets hot")
        XCTAssertTrue(page.take(PilotTextStep.read(#"{"join_to_line_above": "and it gets hot"}"#)!))
        XCTAssertEqual(page.field.text, "Feedback\n\t•\tThe screen is bright\n\t•\tThe fan is loud and it gets hot")
        XCTAssertTrue(page.take(PilotTextStep.read(#"{"remove_line": "The screen is bright"}"#)!))
        XCTAssertEqual(page.field.text, "Feedback\n\t•\tThe fan is loud and it gets hot")
        XCTAssertFalse(page.take(.join("Feedback")), "there's no line above it")
        var field = PilotField(text: "Feedback\nThe fan is loud\nand it gets hot\n")
        field.drawnMarks = [9: "•", 25: "•"]
        XCTAssertEqual(PilotTextStep.join("• and it gets hot").range(in: field), NSRange(location: 24, length: 1))
        XCTAssertEqual(PilotTextStep.join("\n• and it gets hot").range(in: field), NSRange(location: 24, length: 1), "with the break taken along")
        XCTAssertEqual(PilotTextStep.removeLine("The fan").range(in: field), NSRange(location: 8, length: 16))
    }

    func testWholeLinesAreSelected() {
        var field = PilotField(text: "Shopping\nMilk\nEggs\nBread\n")
        field.drawnMarks = [9: "•", 14: "•", 19: "•"]
        let step = PilotTextStep.read(#"{"select_lines": ["Milk", "Bread"]}"#)
        XCTAssertEqual(step, .lines("Milk", "Bread"))
        XCTAssertEqual(step?.range(in: field), NSRange(location: 9, length: 15))
        XCTAssertEqual(PilotTextStep.lines("Eggs", "Milk").range(in: field), NSRange(location: 9, length: 9), "the other way round")
        XCTAssertNil(PilotTextStep.lines("Milk", "Cheese").range(in: field))
    }

    func testLinesComeOutWhole() {
        var lines = PilotWriter.Lines()
        XCTAssertEqual(lines.add("{\"a"), [])
        XCTAssertEqual(lines.add("\": 1}\n{"), ["{\"a\": 1}"])
        XCTAssertEqual(lines.add("}"), [])
        XCTAssertEqual(lines.finish(), ["{}"])
        XCTAssertEqual(lines.finish(), [])
    }

    func testTheModelSeesWhereTheCursorIs() {
        var field = Page("One two three").field
        field.selection = NSRange(location: 4, length: 3)
        let question = PilotWriter.question("make it bold", orMaybe: "make it old", field: field, menus: "Format: Bold cmd+b", earlier: [])
        XCTAssertTrue(question.contains("One ⟦two⟧ three"))
        XCTAssertTrue(question.contains("make it old"))
    }

    // MARK: With real models

    /// The Anthropic key saved in Skyfall's Settings. Only for tests that are asked for.
    @MainActor
    static func claude() throws -> (provider: Provider, key: String) {
        guard let key = KeychainStore().read(account: SkyfallStore.anthropicAccount), !key.isEmpty else { throw XCTSkip("no Anthropic key") }
        return (SkyfallStore.anthropic, key)
    }

    static let menus = """
    Edit: Undo cmd+z, Cut cmd+x, Copy cmd+c, Paste cmd+v, Delete, Select All cmd+a
    Format: Font > (Show Fonts cmd+t, Bold cmd+b, Italic cmd+i, Underline cmd+u), Text > (Align Left, Centre, Align Right), Title cmd+shift+t, Bulleted List cmd+shift+7, Numbered List cmd+shift+9
    """

    /// Every writing task, with made-up text: `TEST_RUNNER_PILOT_LIVE=<file to write to>`.
    @MainActor
    func testEditingWithRealModels() async throws {
        guard let out = ProcessInfo.processInfo.environment["PILOT_LIVE"] else { throw XCTSkip("only on request") }
        let (provider, key) = try Self.claude()
        var report: [String] = []
        for (model, round) in [("claude-sonnet-5-5", 1), ("claude-sonnet-5-5", 2), ("claude-sonnet-5-5", 3), ("claude-haiku-5-5", 1), ("claude-haiku-5-5", 2)] {
            report.append("-- \(model), round \(round)")
            var right = 0, all = 0, firsts: [Double] = [], totals: [Double] = []
            for trial in PilotTrials.all where trial.group == .writing {
                guard case .document(_, let text) = trial.stage else { continue }
                var page = Page(text.replacingOccurrences(of: "• ", with: "\t•\t")), steps: [String] = [], earlier: [String] = [], before = ""
                for line in trial.lines {
                    before = page.field.text
                    let question = PilotWriter.question(line.words, orMaybe: nil, field: page.field, menus: Self.menus, earlier: earlier)
                    let began = Date()
                    var first: Double?, lines = PilotWriter.Lines(), failed = false
                    func take(_ new: [String]) {
                        for line in new {
                            steps.append(line)
                            if let step = PilotTextStep.read(line) {
                                if first == nil { first = Date().timeIntervalSince(began) }
                                if !page.take(step) { failed = true }
                            }
                        }
                    }
                    for try await event in PilotClaudeBrain.sharedClient.streamChat(PilotWriter.request(question, model: model, provider: provider, apiKey: key, headers: [])) {
                        if case .text(let more) = event { take(lines.add(more)) }
                    }
                    take(lines.finish())
                    if failed { steps.append("(a step couldn't be done)") }
                    if let first { firsts.append(first) }
                    totals.append(Date().timeIntervalSince(began))
                    earlier.append("They said: \(line.words)")
                }
                var evidence = PilotTrialEvidence()
                evidence.text = page.field.text
                evidence.textBefore = before
                let title = text.components(separatedBy: "\n")[0]
                evidence.looks = [PilotTrialLook(text: title, font: page.bold.contains { $0.contains(title) } ? "X-Bold" : "X", size: 16), PilotTrialLook(text: String(text.dropFirst(title.count)), font: "X", size: 16)]
                let wrong = trial.wants.filter { !$0.holds(evidence) }.map(\.what)
                all += 1
                right += wrong.isEmpty ? 1 : 0
                report.append("\(wrong.isEmpty ? "ok   " : "WRONG") \(model) · \(trial.id) · first \(String(format: "%.2f", firsts.last ?? 0)) s, all \(String(format: "%.2f", totals.last ?? 0)) s" + (wrong.isEmpty ? "" : " · \(wrong) · \(page.field.text.debugDescription) asked \(page.asked)") + "\n        " + steps.joined(separator: " "))
                try report.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
            firsts.sort(); totals.sort()
            report.append("== \(model): \(right) of \(all) right · first step median \(String(format: "%.2f", firsts[firsts.count / 2])) s, slowest \(String(format: "%.2f", firsts.last!)) · all done median \(String(format: "%.2f", totals[totals.count / 2])) s")
            try report.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
