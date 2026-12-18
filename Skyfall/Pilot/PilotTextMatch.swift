import Foundation

/// Text comparison that ignores case, spaces and punctuation: "1234" is there when the screen
/// says "1,234".
enum PilotTextMatch {
    static func compact(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func contains(_ text: String, _ wanted: String) -> Bool {
        if text.lowercased().contains(wanted.lowercased()) { return true }
        let needle = compact(wanted)
        return !needle.isEmpty && compact(text).contains(needle)
    }
}
