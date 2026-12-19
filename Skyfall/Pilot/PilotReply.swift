import Foundation

/// What Skyfall says back, kept short enough to read at a glance and to hear in a breath.
///
/// Haiku sometimes answered with a paragraph, read out in full while the user waited (19 December 2026).
/// Claude is asked for a sentence or two; this keeps to that whatever comes back: whole sentences while
/// they fit, two at most, and a question at the end is always kept. The full reply is in the session log.
enum PilotReply {
    /// Words at most, on screen and out loud.
    static let mostWords = 40

    static func brief(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard count(trimmed) > mostWords else { return trimmed }
        var sentences: [String] = []
        trimmed.enumerateSubstrings(in: trimmed.startIndex..., options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty { sentences.append(sentence) }
        }
        let question = sentences.count > 1 && sentences.last?.hasSuffix("?") == true ? sentences.last : nil
        var kept: [String] = []
        var used = question.map(count) ?? 0
        for sentence in sentences.dropLast(question == nil ? 0 : 1) {
            let words = count(sentence)
            if !kept.isEmpty, used + words > mostWords { break }
            kept.append(sentence)
            used += words
            if kept.count == 2 { break }
        }
        if let question { kept.append(question) }
        let brief = kept.joined(separator: " ")
        // A single very long sentence is cut at a word.
        let words = brief.split(whereSeparator: \.isWhitespace)
        return words.count > mostWords + 15 ? words.prefix(mostWords).joined(separator: " ") + "…" : brief
    }

    private static func count(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }
}
