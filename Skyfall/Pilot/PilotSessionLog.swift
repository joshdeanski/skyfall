import Foundation

/// The files of one session (from opening the capsule until it's closed or Skyfall quits), kept
/// in ~/Library/Logs/Skyfall/Sessions so a run can be reviewed afterwards. Developer mode only
/// (`SkyfallDeveloper`): otherwise the session is followed the same way, but nothing is written.
///
/// - `Pilot <date>.txt`: the short, readable log. One block per request, a few lines per step.
/// - `Pilot <date> details/`: everything else. `details.txt` (tokens and cost at the top, then every event), and for each step
///   `step-NNN.jpg` (the screenshot the model saw) and `step-NNN.txt` (exactly what it was sent).
///
/// Details show whatever was on screen, so they stay on this Mac, are readable only by the user,
/// have codes masked in their text, and are deleted after a week.
final class PilotSessionLog: @unchecked Sendable {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Skyfall/Sessions", isDirectory: true)
    }

    static let detailsSuffix = " details"
    static let detailsLifetime: TimeInterval = 7 * 86_400

    let url: URL
    let detailsFolder: URL
    /// Off outside developer mode: the session is followed as usual (steps, spend), but nothing is written.
    let keeps: Bool
    private let handle: FileHandle?
    private let detailsHandle: FileHandle?
    /// Writes over the room kept at the top of details.txt, so it's right even if Skyfall crashes.
    private let topHandle: FileHandle?
    private let started = Date()
    private let queue = DispatchQueue(label: "skyfall.sessionlog", qos: .utility)

    init?(keeps: Bool = true, header: [String], in folder: URL = PilotSessionLog.folder) {
        self.keeps = keeps
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "Skyfall \(formatter.string(from: started))"
        url = folder.appendingPathComponent(name + ".txt")
        detailsFolder = folder.appendingPathComponent(name + Self.detailsSuffix, isDirectory: true)
        guard keeps else {
            handle = nil; detailsHandle = nil; topHandle = nil
            return
        }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: url) else { return nil }
        self.handle = handle
        try? fm.createDirectory(at: detailsFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let details = detailsFolder.appendingPathComponent("details.txt")
        fm.createFile(atPath: details.path, contents: nil, attributes: [.posixPermissions: 0o600])
        detailsHandle = try? FileHandle(forWritingTo: details)
        topHandle = try? FileHandle(forWritingTo: details)
        try? detailsHandle?.write(contentsOf: Self.fitted(""))
        var lines = ["Skyfall session — started \(Self.stamp(started))"]
        lines.append(contentsOf: header)
        lines.append("Details: “\(detailsFolder.lastPathComponent)” (screenshots and exactly what the model was sent; deleted after 7 days)")
        lines.append(String(repeating: "=", count: 60))
        write(lines.joined(separator: "\n"), timestamp: false)
    }

    /// Appends to the short log, and to the details too, prefixed with the time since the start.
    func write(_ text: String, timestamp: Bool = true) {
        let data = line(text, timestamp: timestamp)
        queue.async { [handle, detailsHandle] in
            try? handle?.write(contentsOf: data)
            try? detailsHandle?.write(contentsOf: data)
        }
    }

    /// Replaces the first lines of details.txt, which are always the same size.
    func top(_ text: String) {
        let data = Self.fitted(text)
        queue.async { [topHandle] in
            try? topHandle?.seek(toOffset: 0)
            try? topHandle?.write(contentsOf: data)
        }
    }

    static func fitted(_ text: String) -> Data {
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        lines += Array(repeating: "", count: max(0, PilotSpendTable.lines - lines.count))
        return lines.prefix(PilotSpendTable.lines).reduce(into: Data()) { data, line in
            var bytes = Data(line.utf8.filter { $0 < 128 }.prefix(PilotSpendTable.width - 1))
            bytes.append(Data(repeating: 32, count: PilotSpendTable.width - 1 - bytes.count))
            data += bytes + [10]
        }
    }

    /// Appends to the short log only (for text whose parts are already in the details).
    func writeShort(_ text: String, timestamp: Bool = true) {
        let data = line(text, timestamp: timestamp)
        queue.async { [handle] in try? handle?.write(contentsOf: data) }
    }

    /// Appends to the details only.
    func detail(_ text: String) {
        let data = line(text, timestamp: true)
        queue.async { [detailsHandle] in try? detailsHandle?.write(contentsOf: data) }
    }

    /// Adds a text file to the details folder, or appends to it.
    func appendFile(_ name: String, _ text: String) {
        guard keeps else { return }
        let file = detailsFolder.appendingPathComponent(name)
        let data = Data((PilotLogPrivacy.masked(text) + "\n").utf8)
        queue.async {
            if let existing = try? FileHandle(forWritingTo: file) {
                _ = try? existing.seekToEnd()
                try? existing.write(contentsOf: data)
                try? existing.close()
            } else {
                try? data.write(to: file)
            }
        }
    }

    func saveFile(_ name: String, _ data: Data) {
        guard keeps else { return }
        let file = detailsFolder.appendingPathComponent(name)
        queue.async { try? data.write(to: file) }
    }

    func close(reason: String) {
        write("Session ended (\(reason)) after \(Self.offset(Date().timeIntervalSince(started))).")
        queue.sync {
            try? handle?.close()
            try? detailsHandle?.close()
            try? topHandle?.close()
        }
    }

    private func line(_ text: String, timestamp: Bool) -> Data {
        let prefix = timestamp ? "[\(Self.offset(Date().timeIntervalSince(started)))] " : ""
        let body = PilotLogPrivacy.masked(text).replacingOccurrences(of: "\n", with: "\n" + String(repeating: " ", count: prefix.count))
        return Data((prefix + body + "\n").utf8)
    }

    /// Deletes details folders older than a week. The short logs stay. Only ever touches folders
    /// this class made: directly inside the sessions folder, named "Pilot … details".
    static func removeOldDetails(in folder: URL = PilotSessionLog.folder, now: Date = Date()) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .isSymbolicLinkKey]) else { return }
        for item in items where item.lastPathComponent.hasPrefix("Skyfall ") && item.lastPathComponent.hasSuffix(detailsSuffix) {
            guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let created = values.creationDate, now.timeIntervalSince(created) > detailsLifetime else { continue }
            try? fm.removeItem(at: item)
        }
    }

    static func offset(_ seconds: TimeInterval) -> String {
        let total = max(0, seconds)
        let minutes = Int(total) / 60
        return String(format: "%02d:%06.3f", minutes, total - Double(minutes * 60))
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}

// MARK: - Privacy

/// Masks one-time codes in log text. A screenshot can still show them.
enum PilotLogPrivacy {
    private static let hints = ["verification", "one-time", "one time", "passcode", "security code", "login code", "sign-in code",
                                "your code", "code is", "confirmation code", "authentication code", "2fa", "otp"]

    /// 4–8 digits (or 123-456 / 123 456) that aren't part of a coordinate or a longer number.
    private static let code = try? NSRegularExpression(pattern: #"(?<![\d(,.:@])(?:\d{4,8}|\d{3}[- ]\d{3})(?![\d):]|,\d|\.\d)"#)

    /// A code is often its own piece of text next to the words that announce it, so the lines
    /// around a hint are masked too.
    static func masked(_ text: String) -> String {
        let lower = text.lowercased()
        guard hints.contains(where: lower.contains), let code else { return text }
        var lines = text.components(separatedBy: "\n")
        var near = Set<Int>()
        for (index, line) in lines.enumerated() {
            let lowerLine = line.lowercased()
            if hints.contains(where: lowerLine.contains) { near.formUnion(max(0, index - 3)...min(lines.count - 1, index + 3)) }
        }
        for index in near {
            let line = lines[index]
            lines[index] = code.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "••••••")
        }
        return lines.joined(separator: "\n")
    }
}
