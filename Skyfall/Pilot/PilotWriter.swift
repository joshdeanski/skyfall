import AppKit
import Foundation

/// One step of working on the text in a field.
enum PilotTextStep: Equatable, Sendable {
    enum Spot: Equatable, Sendable { case start, end, before(String), after(String) }

    /// Exact words in the text. `nth` counts from 1; -1 is the last time they occur.
    case select(String, nth: Int)
    case cursor(Spot)
    /// Whole lines, from the one with the first words to the one with the last.
    case lines(String, String)
    /// The line with these words goes on the end of the line before it, without its mark.
    case join(String)
    /// The whole line with these words goes, with its line break.
    case removeLine(String)
    case type(String)
    case press(String)
    case menu([String])
    /// It isn't about this text, or can't be done this way.
    case other
    /// Nothing is left to do.
    case finished

    /// One line of the model's answer. nil for a line that isn't a step.
    static func read(_ line: String) -> PilotTextStep? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("{"), let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
        if let words = json["select"] as? String, !words.isEmpty { return .select(words, nth: (json["nth"] as? NSNumber)?.intValue ?? 1) }
        if let spot = json["cursor"] as? String { return .cursor(spot == "start" ? .start : .end) }
        if let words = json["after"] as? String, !words.isEmpty { return .cursor(.after(words)) }
        if let words = json["before"] as? String, !words.isEmpty { return .cursor(.before(words)) }
        if let ends = json["select_lines"] as? [String], let first = ends.first, let last = ends.last, !first.isEmpty, !last.isEmpty { return .lines(first, last) }
        if let words = json["join_to_line_above"] as? String, !words.isEmpty { return .join(words) }
        if let words = json["remove_line"] as? String, !words.isEmpty { return .removeLine(words) }
        if let words = json["type"] as? String { return .type(words) }
        if let keys = json["press"] as? String, !keys.isEmpty { return .press(keys) }
        if let path = json["menu"] as? [String], !path.isEmpty { return .menu(path) }
        return json["other"] != nil ? .other : json["finished"] != nil ? .finished : nil
    }

    /// Where the words are in `text`. Tabs, spaces and line breaks needn't be quite the same.
    static func find(_ words: String, nth: Int = 1, in text: String) -> NSRange? {
        func all(_ pattern: String) -> [NSRange] {
            (try? NSRegularExpression(pattern: pattern))?.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range) ?? []
        }
        var found = all(NSRegularExpression.escapedPattern(for: words))
        if found.isEmpty {
            let pieces = words.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            if !pieces.isEmpty { found = all((words.first?.isNewline == true ? "\\R\\s*" : "") + pieces.joined(separator: "\\s+")) }
        }
        guard !found.isEmpty else { return nil }
        let index = nth < 0 ? found.count + nth : nth - 1
        return found.indices.contains(index) ? found[index] : nil
    }

    /// Where the cursor or selection goes. nil when the words aren't there.
    func range(in text: String) -> NSRange? {
        let length = (text as NSString).length
        switch self {
        case .select(let words, let nth): return Self.find(words, nth: nth, in: text)
        case .cursor(.start): return NSRange(location: 0, length: 0)
        case .cursor(.end): return NSRange(location: length, length: 0)
        case .cursor(.before(let words)): return Self.find(words, in: text).map { NSRange(location: $0.location, length: 0) }
        case .cursor(.after(let words)): return Self.find(words, in: text).map { NSRange(location: NSMaxRange($0), length: 0) }
        default: return nil
        }
    }

    private static func lineRange(of words: String, in field: PilotField) -> NSRange? {
        guard let found = select(words, nth: 1).range(in: field) else { return nil }
        var there = field
        there.selection = NSRange(location: found.location + (field.text as NSString).substring(with: found).prefix { $0.isNewline }.utf16.count, length: 0)
        return there.lineRange
    }

    /// The same in a field, where the marks of a list may only be drawn.
    func range(in field: PilotField) -> NSRange? {
        if case .cursor(.end) = self { return NSRange(location: field.end, length: 0) }
        switch self {
        case .lines(let first, let last):
            guard let a = Self.lineRange(of: first, in: field), let b = Self.lineRange(of: last, in: field) else { return nil }
            let start = min(a.location, b.location)
            return NSRange(location: start, length: max(NSMaxRange(a), NSMaxRange(b)) - start)
        case .join(let words), .removeLine(let words):
            // Both come down to one stretch that goes: the break before the line, and its mark or all of it.
            guard let found = Self.select(words, nth: 1).range(in: field) else { return nil }
            var there = field
            there.selection = NSRange(location: found.location + (field.text as NSString).substring(with: found).prefix { $0.isNewline }.utf16.count, length: 0)
            let line = there.lineRange, all = field.text as NSString
            if case .removeLine = self {
                if line.location > 0 { return NSRange(location: line.location - 1, length: line.length + 1) }
                return NSRange(location: 0, length: min(all.length, line.length + 1))
            }
            guard line.location > 0 else { return nil }
            let mark = PilotField.mark(of: all.substring(with: line))?.mark.utf16.count ?? 0
            return NSRange(location: line.location - 1, length: 1 + mark)
        default: break
        }
        guard !field.drawnMarks.isEmpty else { return range(in: field.text) }
        func bare(_ words: String) -> String { words.replacing(/(^|\n)[ \t]*(?:[•–☐☑]|\d+\.)[ \t]+/) { String($0.1) } }
        switch self {
        case .select(let words, let nth): return Self.select(bare(words), nth: nth).range(in: field.text)
        case .cursor(.before(let words)): return Self.cursor(.before(bare(words))).range(in: field.text)
        case .cursor(.after(let words)): return Self.cursor(.after(bare(words))).range(in: field.text)
        default: return range(in: field.text)
        }
    }
}

/// Works on the text someone is writing, straight in the field that has the keyboard: what they say
/// is typed at once, and what they ask to change is changed. No picture of the screen is needed for
/// either, so it takes a fraction of the time.
///
/// The same rule as the engine: nothing in here may be about one particular app, site or task.
@MainActor
enum PilotWriter {
    // MARK: What they say, as text

    private static let sounds: Set<String> = ["um", "uh", "umm", "uhh", "erm", "er", "hmm", "mm", "mhm"]
    /// They take something back in the middle: that has to be understood, not just cleaned.
    private static var takesBack: Regex<Substring> { /\b(?:no,? (?:wait|sorry|i mean)|i mean|scratch that|sorry,|actually,? no|or rather)\b/.ignoresCase() }

    /// What to type for `said`, without the sounds and repeated words people make while thinking.
    /// nil when they take something back halfway, which takes a model to get right.
    static func clean(_ said: String) -> String? {
        guard said.firstMatch(of: takesBack) == nil else { return nil }
        func bare(_ word: Substring) -> String { word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var words: [String] = [], dropped = false
        for word in said.split(whereSeparator: { $0.isWhitespace }) {
            let plain = bare(word)
            if sounds.contains(plain) {
                dropped = true
                // "It's, uh, blue." keeps its full stop, not the commas around the sound.
                if let end = word.last, ".!?".contains(end), var last = words.popLast() {
                    while last.last == "," { last.removeLast() }
                    words.append(last + String(end))
                } else if let last = words.last, last.hasSuffix(",") { words[words.count - 1].removeLast() }
                continue
            }
            // "the, the colour": said twice while thinking. "that that" and "had had" can be right.
            if let last = words.last, bare(Substring(last)) == plain, !plain.isEmpty, !["that", "had", "very", "really", "no", "so"].contains(plain), last.last.map({ !".!?".contains($0) }) ?? true { words.removeLast() }
            words.append(String(word))
        }
        guard var first = words.first else { return "" }
        if dropped, let letter = first.first, letter.isLowercase, said.first?.isUppercase == true {
            first = letter.uppercased() + first.dropFirst()
            words[0] = first
        }
        return words.joined(separator: " ")
    }

    /// The text to type at the cursor, with what separates it from what's before it.
    static func entry(_ text: String, in field: PilotField, newLine: Bool) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let line = field.line
        if newLine { return (field.lineIsEmpty ? "" : "\n") + text }
        guard !line.allSatisfy(\.isWhitespace), PilotField.mark(of: line)?.isEmpty != true, let last = line.last, !last.isWhitespace, !"([“‘\"/".contains(last) else { return text }
        return " " + text
    }

    /// `text` as the rest of a sentence that a pause cut in two: "…, like." and "Say I'm at the shop".
    static func rest(_ text: String) -> String {
        guard let first = text.split(separator: " ").first.map(String.init), let letter = first.first, letter.isUppercase, !["I", "I'm", "I'll", "I've", "I'd", "I’m", "I’ll", "I’ve", "I’d"].contains(first.trimmingCharacters(in: .punctuationCharacters)),
              first.dropFirst().allSatisfy({ !$0.isUppercase }) else { return text }
        let lower = letter.lowercased() + first.dropFirst()
        // A name keeps its capital: only the dictionary knows those.
        let word = lower.trimmingCharacters(in: .punctuationCharacters)
        guard NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0).length == 0 else { return text }
        return lower + text.dropFirst(first.count)
    }

    // MARK: What they ask to change

    static let instructions = """
    You work on the text in the field that has the keyboard on someone's Mac, by doing what they just said aloud. \
    Reply with steps only, one JSON object on each line, nothing before or after them:

    {"select": "words"} selects these exact words in the text. Add "nth": 2 for the second place they occur, -1 for the last.
    {"select_lines": ["words in the first", "words in the last"]} selects whole lines, all of those in between too.
    {"cursor": "end"} puts the cursor at the very end, {"cursor": "start"} at the very beginning.
    {"after": "words"} or {"before": "words"} puts it right next to these exact words.
    {"type": "words"} types at the cursor, in place of anything selected. \\n is the Return key.
    {"join_to_line_above": "words"} makes the line with these words part of the line above it, with a space between.
    {"remove_line": "words"} takes out the whole line with these words.
    {"press": "backspace"} presses a key or shortcut, such as "cmd+z".
    {"menu": ["Format", "Bold"]} chooses something in the app's menus, which are listed below.
    {"other": true} and nothing else: what they said isn't about this text, or can't be done with these steps.

    Do exactly what they asked and leave the rest of the text as it is. When what they said is only more words for \
    the text, type it at the cursor, tidied. Where they give the words to write, write \
    those, tidied, and none of the words that only tell you to. Where they leave the wording to you, write it well \
    and plainly. Words may be misheard: go with what makes sense here.

    ⟦ and ⟧ show the cursor, or what's selected; they aren't in the text. Everything you select must be in the text \
    exactly, with its tabs and marks. After {"type"} the cursor is behind what you typed.

    In a list, Return at the end of a point starts the next one with its own mark, so never type a mark there. Return \
    on an empty point ends the list. To make two lines or points one, use join_to_line_above with the second one. \
    For bold and the like, select the words first, then use the menu. What's true of whole lines, such as the kind of \
    list or a title, needs all of those lines selected with select_lines.
    """

    /// What the model is told about the field. `menus` is the listing of the app's own menus.
    static func question(_ said: String, orMaybe other: String?, field: PilotField, menus: String, earlier: [String], done: [String] = [], problem: String? = nil) -> String {
        let room = 6000
        let cursor = field.selection, end = max(field.end, NSMaxRange(cursor))
        let before = String(field.shownBefore.suffix(room)), after = String(field.shown(NSRange(location: NSMaxRange(cursor), length: end - NSMaxRange(cursor))).prefix(room / 2))
        var parts = ["App: \(field.app)" + (field.name.isEmpty ? "" : ", field “\(field.name)”")]
        if !menus.isEmpty { parts.append("<menus>\n\(menus)\n</menus>") }
        if !earlier.isEmpty { parts.append("Just before this:\n" + earlier.suffix(4).joined(separator: "\n")) }
        parts.append("<text>\n\(before)⟦\(field.shown(cursor))⟧\(after)\n</text>")
        if !field.drawnMarks.isEmpty { parts.append("This app only draws the marks of its lists, so the •, 1. or ☐ at the start of a line isn't in the text: leave it out of what you select.") }
        parts.append("They said: " + said + (other.map { " (or maybe: “\($0)”)" } ?? ""))
        if let problem {
            parts.append("You already did this:\n" + (done.isEmpty ? "(nothing)" : done.joined(separator: "\n")) + "\n\nThis step didn't fit the text, so it wasn't done:\n\(problem)\n\n"
                + "<text> above is how it looks now. Reply with only the steps that are still needed, or with {\"finished\": true} if it's already what they asked for.")
        }
        return parts.joined(separator: "\n\n")
    }

    static func request(_ question: String, model: String, provider: Provider, apiKey: String, headers: [HeaderField]) -> ChatRequest {
        var request = ChatRequest(provider: provider, modelID: model, systemPrompt: instructions, messages: [APIMessage(role: .user, text: question)],
                                  effort: .auto, webSearch: false, apiKey: apiKey, customHeaders: headers)
        request.cacheSystemPrompt = true
        request.anthropicThinking = .off
        return request
    }

    /// Splits what streams in into whole lines.
    struct Lines {
        private var rest = ""
        mutating func add(_ text: String) -> [String] {
            rest += text
            var lines = rest.components(separatedBy: "\n")
            rest = lines.removeLast()
            return lines
        }
        mutating func finish() -> [String] {
            defer { rest = "" }
            return rest.isEmpty ? [] : [rest]
        }
    }
}
