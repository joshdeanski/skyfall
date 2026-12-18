import AppKit

/// Names this user's Mac is full of, such as their company's, that speech engines write as the nearest
/// ordinary word. Picked up from the titles of open windows, kept on this Mac, and only ever given to the
/// speech engine that runs on it.
@MainActor
enum PilotNames {
    private static let key = "pilotNames"
    private static let most = 150
    private static var lastTitles: Set<String> = []

    /// Words that were in at least two different titles, the latest first.
    static func known(_ defaults: UserDefaults = .standard) -> [String] {
        seen(defaults).filter { $0.value.titles.count > 1 }.sorted { $0.value.at > $1.value.at }.map(\.value.word)
    }

    static func learn(from titles: [String], _ defaults: UserDefaults = .standard, now: Date = Date()) {
        let new = Set(titles).subtracting(lastTitles)
        lastTitles = Set(titles)
        guard !new.isEmpty else { return }
        var all = seen(defaults), changed = false
        for title in new {
            for word in unusual(in: title) {
                var entry = all[word.lowercased()] ?? Entry(word: word, titles: [], at: 0)
                // A capital tells it's a name, whatever it looked like in an address.
                if word.first?.isUppercase == true { entry.word = word }
                // The same each time Skyfall runs, which `hashValue` isn't.
                let mark = title.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }
                if !entry.titles.contains(mark) { entry.titles = (entry.titles + [mark]).suffix(3) }
                entry.at = now.timeIntervalSince1970
                all[word.lowercased()] = entry
                changed = true
            }
        }
        guard changed else { return }
        if all.count > most { for (word, _) in all.sorted(by: { $0.value.at < $1.value.at }).prefix(all.count - most) { all[word] = nil } }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    /// Words that aren't in the dictionary, or only because the user has taught them to it, and that look
    /// like a name somebody could say.
    static func unusual(in title: String) -> [String] {
        let checker = NSSpellChecker.shared
        // A title shortened in the middle has half a word on either side.
        let whole = title.contains("…") ? title.components(separatedBy: "…").enumerated().map { $0.offset == 0 ? String($0.element.split(separator: " ", omittingEmptySubsequences: false).dropLast().joined(separator: " ")) : String($0.element.drop { !$0.isWhitespace }) }.joined(separator: " ") : title
        return Set(whole.split { !$0.isLetter }.map(String.init)).filter { word in
            (4...18).contains(word.count) && word.lowercased().contains { "aeiouy".contains($0) } && word.dropFirst().allSatisfy(\.isLowercase)
                && (checker.hasLearnedWord(word) || checker.hasLearnedWord(word.lowercased())
                    || checker.checkSpelling(of: word.lowercased(), startingAt: 0).length > 0 && checker.checkSpelling(of: word.capitalized, startingAt: 0).length > 0)
        }.sorted()
    }

    // MARK: Names in what was heard

    /// What was said with the names in it as they're written. Where what was heard is no word at all, or is the
    /// name with other spaces and dots, that's put right. Where it's an ordinary word that only sounds like a
    /// name, both are possible, and `other` has the one with the name.
    static func corrected(_ said: String, _ names: [String]) -> (text: String, other: String?) {
        var text = said, other: String?
        for name in names {
            let wanted = plain(name)
            guard wanted.count >= 4 else { continue }
            let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
            // The longest stretch first: "Jane Doe ski@example.com" for "jane.doeski@example.com".
            search: for length in stride(from: min(5, tokens.count), through: 1, by: -1) {
                for start in 0...(tokens.count - length) {
                    let stretch = tokens[start..<(start + length)].joined(separator: " "), heard = plain(stretch)
                    guard !heard.isEmpty, !stretch.contains(name) else { continue }
                    let end = String(stretch.reversed().prefix { ".,!?;:".contains($0) }.reversed())
                    func with(_ words: String) -> String { (tokens[..<start] + [words + end] + tokens[(start + length)...]).joined(separator: " ") }
                    if heard == wanted, length > 1 || name.contains(where: { !$0.isLetter }) { text = with(name); break search }
                    guard length == 1 else { continue }
                    // "GetAcme" and "GetAckme": the last part of words that were written as one.
                    let parts = split(stretch.trimmingCharacters(in: .punctuationCharacters))
                    guard let last = parts.last, plain(last) == wanted && parts.count > 1 || isClose(plain(last), wanted) else { continue }
                    let words = (parts.dropLast() + [name]).joined(separator: " ")
                    if parts.count > 1 { text = with(words); break search }
                    other = with(words)
                    break search
                }
            }
        }
        return (text, other == text ? nil : other)
    }

    /// Letters, digits and @, in lower case.
    private static func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "@" } }

    /// "GetEmploy" is "Get" and "Employ".
    private static func split(_ word: String) -> [String] {
        var parts: [String] = []
        for letter in word {
            if letter.isUppercase, let last = parts.last?.last, last.isLowercase { parts.append(String(letter)) } else if parts.isEmpty { parts = [String(letter)] } else { parts[parts.count - 1].append(letter) }
        }
        return parts
    }

    /// One letter different, in a word long enough for that to mean something.
    private static func isClose(_ a: String, _ b: String) -> Bool {
        guard a != b, a.count == b.count, a.count >= 5 else { return false }
        return zip(a, b).count { $0 != $1 } == 1
    }

    private struct Entry: Codable { var word: String, titles: [Int], at: Double }
    private static func seen(_ defaults: UserDefaults) -> [String: Entry] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    static func forgetForTest() { lastTitles = [] }
}
