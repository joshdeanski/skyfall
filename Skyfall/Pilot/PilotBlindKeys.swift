import Foundation

/// Typing where the app doesn't tell what has the keyboard. After Tab that may be a button, and then the
/// first space in a sentence presses it: on 18 December 2026 an email went out that way, with nobody
/// having asked for it. So there, words are pasted, which can't press anything, and no key that could
/// press something is used unless the user has asked for it to go.
enum PilotBlindKeys {
    enum Step: Equatable {
        case type(String), paste(String), tab
        /// Return at the end of the text. Only when it's certain that it doesn't send anything.
        case goes
    }

    /// How to put in `text`. `isBlind` is whether Tab was the last thing to move the keyboard.
    static func steps(for text: String, isBlind: Bool) -> [Step] {
        var steps: [Step] = [], blind = isBlind
        let pieces = text.components(separatedBy: "\t")
        for (index, piece) in pieces.enumerated() {
            if index > 0 { steps.append(.tab); blind = true }
            let goes = index == pieces.count - 1 && piece.hasSuffix("\n"), words = goes ? String(piece.dropLast()) : piece
            // Return between lines could press or send something too.
            if !words.isEmpty { steps.append(blind || words.contains(where: \.isNewline) ? .paste(words) : .type(words)) }
            if goes { steps.append(.goes) }
        }
        return steps
    }

    /// Whether these keys move the keyboard to something that isn't known.
    static func movesBlindly(_ keys: String) -> Bool { parts(keys).contains { $0 == "tab" || $0 == "shift+tab" } }

    /// Whether these keys press whatever has the keyboard, when that isn't known: Return or the space bar
    /// after Tab, also in one go. Return with ⌘ or ⌃ sends in most places where people write.
    static func mayPress(_ keys: String, isBlind: Bool, hasTyped: Bool) -> Bool {
        var blind = isBlind
        for part in parts(keys) {
            if part == "tab" || part == "shift+tab" { blind = true; continue }
            let key = part.split(separator: "+").last.map(String.init) ?? part, held = part.split(separator: "+").dropLast().map(String.init)
            guard ["return", "enter", "space"].contains(key) else { continue }
            if blind, !held.contains("shift") || key == "space" { return true }
            if hasTyped, key != "space", held.contains(where: { ["cmd", "command", "⌘", "ctrl", "control", "⌃", "meta", "super"].contains($0) }) { return true }
        }
        return false
    }

    private static func parts(_ keys: String) -> [String] { keys.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) }
}
