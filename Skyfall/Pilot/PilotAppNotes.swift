import Foundation

/// What Skyfall has found works in each app, in its own words, kept on this Mac.
///
/// Nothing about any app is written into Skyfall. When something in an app took Claude more than one
/// try, it can leave a line for next time ("DaVinci Resolve: Zoom to Fit needs a click in the timeline
/// first"), and the next job in that app starts with those lines next to its menus. So it gets better at
/// whatever apps its user uses, the more they use it.
enum PilotAppNotes {
    /// Lines kept for each app, newest first.
    static let mostPerApp = 12
    /// Characters in one line.
    static let longest = 240

    static var folder: URL { StorageLayout().rootURL.appendingPathComponent("App notes", isDirectory: true) }

    static func notes(for app: String, in folder: URL = folder) -> [String] {
        guard !app.isEmpty, let text = try? String(contentsOf: file(for: app, in: folder), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Keeps "App: what worked". Returns the app it was kept for, or nil when it isn't in that form.
    @discardableResult
    static func add(_ line: String, in folder: URL = folder) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let app = line[..<colon].trimmingCharacters(in: .whitespaces)
        var note = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard (2...40).contains(app.count), note.count >= 8 else { return nil }
        // A long one is kept as several, a sentence or more each, so nothing is cut off.
        let parts = chunks(of: note)
        note = parts.first ?? note
        var kept = notes(for: app, in: folder)
        for part in parts.reversed() { kept = [part] + kept.filter { $0.lowercased() != part.lowercased() } }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? kept.prefix(mostPerApp).joined(separator: "\n").write(to: file(for: app, in: folder), atomically: true, encoding: .utf8)
        return app
    }

    /// Whole sentences, up to `longest` characters a piece.
    static func chunks(of note: String) -> [String] {
        guard note.count > longest else { return [note] }
        var sentences: [String] = []
        note.enumerateSubstrings(in: note.startIndex..., options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespaces), !sentence.isEmpty { sentences.append(sentence) }
        }
        var pieces: [String] = [], piece = ""
        for sentence in sentences {
            if !piece.isEmpty, piece.count + sentence.count + 1 > longest { pieces.append(piece); piece = "" }
            piece = piece.isEmpty ? sentence : piece + " " + sentence
        }
        if !piece.isEmpty { pieces.append(piece) }
        return pieces.map { $0.count > longest ? String($0.prefix(longest - 1)) + "…" : $0 }
    }

    // MARK: The note taker

    /// For the quick model that reads a job's steps in the background.
    static let takerInstructions = """
    You read the steps an assistant took on a Mac. Each step starts with the app it was in, in brackets, \
    then the action and what came of it. If some of them show the assistant struggling, and then what \
    worked, or what doesn't work in an app, write that down for next time: at most two lines, each \
    starting with the name of the app it's about, as in the brackets, then a colon, then what works, \
    such as a menu path, a shortcut, where a setting is, what to click first, or what to avoid. About \
    the app itself, never about this user's files, names or request, and only what the steps show. \
    If nothing is worth keeping, reply NONE.
    """

    static func takerQuestion(app: String, request: String, steps: [String]) -> String {
        "App: \(app)\nThe user asked: \(request)\nSteps, oldest first:\n" + steps.joined(separator: "\n")
    }

    /// The lines worth keeping from what the note taker said, each starting with the app's name. A line
    /// that names one of `apps` keeps it; one that doesn't goes to `app`, the one in front. A note about
    /// DaVinci Resolve went to Notes, which was in front when it was made (19 December 2026).
    static func lines(fromTaker text: String, app: String, apps: Set<String> = []) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-•* ")) }
            .filter { !$0.isEmpty && $0.uppercased() != "NONE" && $0.count >= 12 }
            .prefix(2)
            .map { line in
                if let colon = line.firstIndex(of: ":") {
                    let named = line[..<colon].trimmingCharacters(in: .whitespaces)
                    if named.lowercased() == app.lowercased() || apps.contains(where: { $0.lowercased() == named.lowercased() }) { return line }
                }
                return "\(app): \(line)"
            }
    }

    static func forgetAll(in folder: URL = folder) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// For Claude, next to the app's menus.
    static func listing(for app: String) -> String? {
        let lines = notes(for: app)
        guard !lines.isEmpty else { return nil }
        return "What you found worked in \(app) in earlier jobs:\n" + lines.map { "- \($0)" }.joined(separator: "\n")
    }

    private static func file(for app: String, in folder: URL) -> URL {
        let safe = app.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return folder.appendingPathComponent((safe.isEmpty ? "app" : safe) + ".txt")
    }
}
