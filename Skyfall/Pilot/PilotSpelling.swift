import AppKit

/// Speech engines and models write American English. Where the user's own English has another spelling,
/// such as "colour", that's the one to use. macOS knows both, so there's no list of words in here.
@MainActor
enum PilotSpelling {
    static func local(_ text: String, language: String = Locale.current.identifier) -> String {
        let checker = NSSpellChecker.shared, own = String(language.prefix { $0 != "@" }).replacingOccurrences(of: "-", with: "_")
        guard own.hasPrefix("en_"), own != "en_US", checker.availableLanguages.contains(own), checker.availableLanguages.contains("en") || checker.availableLanguages.contains("en_US") else { return text }
        func isWord(_ word: String, _ language: String) -> Bool { checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0 }
        // At the start of a sentence a capital says nothing. Elsewhere it's a name, and stays as it is.
        let starts = Set(text.matches(of: /(?:^|[.!?]\s+)(\p{L}+)/).map { String($0.1) })
        var result = text
        for word in Set(text.split { !$0.isLetter }.map(String.init)) where word.count > 3 {
            let isCapital = word.first?.isUppercase == true
            if isCapital, !starts.contains(word) { continue }
            let plain = word.lowercased()
            guard !isWord(plain, own), isWord(plain, "en_US") else { continue }
            let guesses = (checker.guesses(forWordRange: NSRange(location: 0, length: plain.utf16.count), in: plain, language: own, inSpellDocumentWithTag: 0) ?? []).filter { $0.first == plain.first }
            // The right one is a word here but not there ("colour"), or has the same letters ("centre").
            // Everything else it suggests is another word.
            guard let mine = guesses.first(where: { !isWord($0, "en_US") }) ?? guesses.first(where: { $0.sorted() == plain.sorted() }), let place = try? Regex("\\b\(word)\\b") else { continue }
            result = result.replacing(place, with: isCapital ? mine.prefix(1).uppercased() + mine.dropFirst() : mine)
        }
        return result
    }
}
