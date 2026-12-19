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
    static let longest = 180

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
        if note.count > longest { note = String(note.prefix(longest - 1)) + "…" }
        let kept = [note] + notes(for: app, in: folder).filter { $0.lowercased() != note.lowercased() }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? kept.prefix(mostPerApp).joined(separator: "\n").write(to: file(for: app, in: folder), atomically: true, encoding: .utf8)
        return app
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
