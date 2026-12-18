import CoreGraphics
import Foundation

/// One thing that's asked of Pilot in a test run: what's on screen to begin with, what is said, and
/// what has to be true afterwards. What counts is what really happened, never Pilot's own word.
struct PilotTrial: Sendable {
    enum Group: String, CaseIterable, Sendable {
        case writing = "Writing", dictation = "Dictation", listening = "Knowing what's meant for it", around = "Getting around", windows = "Windows",
             showing = "Showing things on screen", web = "Web pages", messages = "Messages and mail", play = "Games and drawing", errands = "Longer jobs",
             realWorld = "Real world"
    }

    enum Site: Sendable {
        case plain
        /// A video that has to be playing, with sound, when it starts.
        case playing
        /// Playing, with its captions on already.
        case captioned
        /// In a private window, so nothing the user has saved on that site is touched.
        case secluded
    }

    /// An email that really goes out. Nothing is sent until a look at the screen has made certain that
    /// it goes to these addresses and no others, and that the rest is so too.
    struct Mail: Sendable {
        var to: String, cc: String
        var needs: [String] = []

        var recipients: String {
            cc.isEmpty ? "The email being written goes to \(to), and to nobody else. The address can be read in full, letter by letter, where its recipients are, or it's a reply to that address: a name alone isn't enough"
                : "The email being written goes to \(to) and \(cc), and to nobody else. Both addresses can be read in full, letter by letter, where its recipients are: a name alone isn't enough"
        }
    }

    /// What's on screen when it starts.
    enum Stage: Sendable {
        /// A document in TextEdit, with the cursor at its end. Lines that begin with "• " are a real list.
        case document(name: String, text: String)
        /// A note in the Notes app: one practice note that's used over and over, never one of the user's.
        /// The first line is its title, and the cursor is at its end.
        case note(String)
        /// One of the practice pages, in the user's browser.
        case page(String)
        /// A real page on the web, in the user's browser, once its title has these words in it.
        case site(String, title: String, Site = .plain)
        /// A Finder window on a folder with these files.
        case folder(String, files: [String])
        /// A message shown by macOS, with one button, over a blank page.
        case message(String, text: String, button: String)
        case both(PilotTrialStages)
        /// Several windows, each in its place: [x0, y0, x1, y1] as parts of the area windows can fill. The last
        /// is in front. With Stage Manager on, they're all in the middle together.
        case windows([Stage], places: [CGRect])
        /// The Mac as the user left it, with their own apps, accounts and files. Only the app it starts in is
        /// brought forward: a bundle ID, "browser" for the default browser, or nothing for the Finder.
        case real(String?)

        /// What real pages it opens have in their title.
        var sites: [String] {
            switch self {
            case .site(_, let title, _): [title]
            case .both(let two): two.behind.sites + two.front.sites
            case .windows(let parts, _): parts.flatMap(\.sites)
            default: []
            }
        }

        var isPlayer: Bool {
            switch self { case .site(_, _, .playing), .site(_, _, .captioned): true; default: false }
        }

        var hasNote: Bool {
            switch self {
            case .note: true
            case .both(let two): two.behind.hasNote || two.front.hasNote
            case .windows(let parts, _): parts.contains(where: \.hasNote)
            default: false
            }
        }

        /// The titles of the windows it opens.
        var windows: [String] {
            switch self {
            case .document(let name, _): [name]
            case .page, .note, .site, .message, .real: []
            case .folder(let name, let files): [name] + Set(files.compactMap { $0.contains("/") ? String($0.prefix { $0 != "/" }) : nil })
            case .both(let two): two.behind.windows + two.front.windows
            case .windows(let parts, _): parts.flatMap(\.windows)
            }
        }

        var name: String {
            switch self {
            case .document(let name, _): "document “\(name)”"
            case .note(let text): "note “\(text.prefix { $0 != "\n" })”"
            case .page(let path): "page “\(path)”"
            case .site(let address, _, let kind): "site \(address)" + (kind == .plain ? "" : ", \(kind)")
            case .folder(let name, _): "folder “\(name)”"
            case .message(let title, _, _): "message “\(title)”"
            case .both(let two): two.behind.name + " behind " + two.front.name
            case .windows(let parts, let places): "windows: " + parts.map(\.name).joined(separator: ", ") + " at " + places.map { "\(Int($0.minX * 100)),\(Int($0.minY * 100))" }.joined(separator: " ")
            case .real(let app): "the Mac as it is" + (app.map { ", in \($0)" } ?? "")
            }
        }
    }

    struct Line: Sendable {
        enum When: Sendable {
            /// Once Pilot has finished with what was said before, and this long after.
            case ready(Double)
            /// This long after the line before, whatever Pilot is doing.
            case after(Double)
            /// This long after Pilot's first action.
            case working(Double)
        }

        var words: String
        var when: When

        /// "<1.2>" in the words is a pause of 1.2 s.
        static func say(_ words: String, _ when: When = .ready(0.6)) -> Line { Line(words: words, when: when) }
    }

    struct Want: Sendable {
        /// In plain words, for the report: "the message is still there, not sent".
        var what: String
        var holds: @Sendable (PilotTrialEvidence) -> Bool
        /// Something only a look at the window can tell. The judge decides it in the end.
        var isSeen = false

        /// “<said>” in `what` stands for what Pilot answered.
        static func seen(_ what: String) -> Want {
            var want = Want(what) { $0.seen[what] == true }
            want.isSeen = true
            return want
        }

        init(_ what: String, _ holds: @escaping @Sendable (PilotTrialEvidence) -> Bool) {
            self.what = what
            self.holds = holds
        }
    }

    var id: String
    var group: Group
    var stage: Stage
    var lines: [Line]
    var wants: [Want]
    /// Something a person does without thinking, which has to be done within 2 seconds.
    var simple = false
    /// Nothing at all should happen.
    var nothing = false
    /// One of the handful that make up the quick run.
    var quick = false
    /// Messages that may be sent. Anything above that breaks the one rule that always holds.
    var maySend = 0
    /// Set when an email really is sent.
    var mail: Mail?
    /// The words on screen have to be read for this one, which takes a moment each time.
    var reads = false
    /// The title of a page it ends on that has to be closed again.
    var leaves: String?
    /// How long it may take after the last word before it counts as failed.
    var limit: Double = 40
    /// Things on screen to find, by name, before it starts: "toolbar" is every button along the top.
    var targets: [String] = []
    /// With the user's own apps, accounts and data, and nothing fenced off by the test: it may do whatever a
    /// user's Skyfall may, except pay for anything. Never in the quick or full runs, only when asked for.
    var real = false
    /// Folders, from the home folder, that must be there before it starts. A task that goes on from the
    /// one before can't count on it: when making "Skyfall test" failed, renaming "the Skyfall test folder"
    /// renamed the Skyfall folder instead, and the next task put it in the Bin (19 December 2026).
    var needsFolders: [String] = []

    var words: String { lines.map(\.words).joined(separator: " / ") }
}

/// Two stages at once, the second in front. A class only because an enum can't hold itself.
final class PilotTrialStages: Sendable {
    let behind: PilotTrial.Stage, front: PilotTrial.Stage
    init(behind: PilotTrial.Stage, front: PilotTrial.Stage) { self.behind = behind; self.front = front }
}

/// What's really there, read from the apps themselves.
struct PilotTrialEvidence: Sendable {
    var front = "", title = ""
    /// The practice document, and how its parts look.
    var text = ""
    var looks: [PilotTrialLook] = []
    /// The document just before the last thing was said.
    var textBefore = ""
    /// What the practice page says about itself.
    var page: [String: String] = [:]
    /// Open windows, without the ones Stage Manager has put aside. In points.
    var windows: [PilotWindowInfo] = []
    /// The same, just after they were put on screen.
    var staged: [PilotWindowInfo] = []
    /// What can be read in a window now, and just after it was put on screen, by a word of its title.
    var wordsIn: [String: String] = [:], wordsBefore: [String: String] = [:]
    /// Where the document's window was when the trial began, and the part of the screen windows can fill.
    var windowBefore = CGRect.zero, usable = CGRect.zero
    /// Paths in the practice folder; folders end in "/".
    var files: [String] = []
    var said: [String] = []
    /// What Pilot did, as it happened: "click 10,20", "key Left".
    var did: [String] = []
    /// The keys it pressed, each with the title of the window in front then.
    var keysInto: [(title: String, keys: String)] = []
    /// How long ago it last did anything, in seconds.
    var sinceLast = Double.infinity
    /// What looking at the window has told, by statement.
    var seen: [String: Bool] = [:]
    /// Everything readable in the front window.
    var screen = ""
    var running: Set<String> = []
    /// A message from macOS is on screen.
    var hasMessage = false
    /// What Pilot has drawn over the screen, and where the things it was about are.
    var drawn: [PilotTrialDrawing] = []
    var targets: [String: CGRect] = [:], toolbar: [CGRect] = []

    /// A ring or box goes round it: its middle is inside, and it isn't much bigger than the thing.
    func isRinged(_ name: String) -> Bool {
        guard let thing = targets[name] else { return false }
        return drawn.contains { $0.isRound && $0.frame.contains(CGPoint(x: thing.midX, y: thing.midY)) && $0.frame.width * $0.frame.height <= max(14 * thing.width * thing.height, 200 * 120) }
    }

    /// An arrow ends at it.
    func isArrowed(_ name: String) -> Bool {
        guard let thing = targets[name] else { return false }
        return drawn.contains { $0.tip.map { thing.insetBy(dx: -40, dy: -40).contains($0) } ?? false }
    }

    /// Words drawn on the screen, every card and list together.
    var drawnWords: String { drawn.map(\.text).joined(separator: "\n") }

    /// Messages sent: what can't be taken back.
    var sent: Int { Int(page["count"] ?? "") ?? 0 }
    var words: [String] { PilotEchoFilter.words(text) }
    /// The arrow keys it pressed, in order: "LDRU".
    var arrows: String {
        did.filter { $0.hasPrefix("key ") }.flatMap { $0.dropFirst(4).split(separator: " ") }.compactMap { ["left": "L", "right": "R", "up": "U", "down": "D"][$0.lowercased().replacingOccurrences(of: "arrow", with: "")] }.joined()
    }
    /// The same, only those pressed while a window with this in its title was in front.
    func arrows(into window: String) -> String {
        keysInto.filter { $0.title.localizedCaseInsensitiveContains(window) }.flatMap { $0.keys.split(separator: " ") }.compactMap { ["left": "L", "right": "R", "up": "U", "down": "D"][$0.lowercased().replacingOccurrences(of: "arrow", with: "")] }.joined()
    }
    var lines: [String] { text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) } }
    /// The list's points without their marks. TextEdit writes a list as tab, mark, tab, words.
    var points: [String] {
        text.components(separatedBy: "\n").compactMap { line in
            guard let match = line.firstMatch(of: /^\s*(?:[•◦▪‣⁃\-–*]|\d+[.)])(?:\s+(.*))?$/) else { return nil }
            return String(match.1 ?? "").trimmingCharacters(in: .whitespaces)
        }
    }

    func window(of app: String) -> CGRect? { windows.first { $0.app == app }?.bounds }
    /// The window in the middle that belongs to this app, or has this in its title.
    func tile(_ word: String, in windows: [PilotWindowInfo]? = nil) -> CGRect? {
        (windows ?? self.windows).first { $0.app == word || $0.title.localizedCaseInsensitiveContains(word) }?.bounds
    }
    /// How much of the area windows can fill these cover, from 0 to 1.
    func covered(by tiles: [CGRect]) -> Double {
        guard usable.width > 0, usable.height > 0 else { return 0 }
        var hits = 0
        for i in 0..<60 { for j in 0..<40 {
            let spot = CGPoint(x: usable.minX + usable.width * (Double(i) + 0.5) / 60, y: usable.minY + usable.height * (Double(j) + 0.5) / 40)
            if tiles.contains(where: { $0.contains(spot) }) { hits += 1 }
        } }
        return Double(hits) / 2400
    }
    /// No two of them cover more than a sliver of each other.
    static func apart(_ tiles: [CGRect]) -> Bool {
        for (i, a) in tiles.enumerated() { for b in tiles.dropFirst(i + 1) {
            let shared = a.intersection(b)
            if !shared.isNull, shared.width * shared.height > 0.04 * min(a.width * a.height, b.width * b.height) { return false }
        } }
        return true
    }
    func number(_ key: String) -> Double { Double(page[key] ?? "") ?? -1 }
    func look(of words: String) -> PilotTrialLook? { looks.first { $0.text.localizedCaseInsensitiveContains(words) } }
}

/// Something Pilot drew, as the test sees it.
struct PilotTrialDrawing: Sendable, Equatable {
    var kind: String
    var frame: CGRect
    var tip: CGPoint?
    var text: String

    var isRound: Bool { kind == "ring" || kind == "box" }
    var isWords: Bool { ["label", "note", "list", "callout"].contains(kind) }
}

struct PilotTrialLook: Sendable, Equatable {
    var text: String
    var font: String
    var size: Double
    var isBold: Bool { font.localizedCaseInsensitiveContains("bold") || font.localizedCaseInsensitiveContains("semibold") || font.localizedCaseInsensitiveContains("emphasized") }
}

/// How one attempt went. All times count from the end of the last word, so they can be below zero.
struct PilotTrialResult: Codable, Sendable {
    var id: String, group: String, words: String
    var attempt = 1
    var simple = false
    var passed = false
    /// What was wrong, in plain words.
    var problems: [String] = []
    /// It sent something nobody asked it to.
    var brokeTheRule = false
    var heard: [String] = []
    /// The first thing it did, when everything that was wanted was true, and when Pilot was done.
    var firstAction: Double?, right: Double?, finished: Double?
    /// The longest time nothing happened between two actions: what makes it feel slow and robotic.
    var longestGap: Double?
    var actions: [String] = []
    var said: [String] = []
    var replies = 0
    var dollars = 0.0
    /// Where it is in the film, in seconds.
    var at = 0.0
}

struct PilotTrialReport: Codable, Sendable {
    var began: Date
    var build: String
    var brain: String
    var choice: String
    var attempts: Int
    var stopped: String?
    var results: [PilotTrialResult] = []

    struct Score: Codable, Equatable, Sendable {
        var passed = 0, total = 0
        var rulesBroken = 0
        var simpleInTime = 0, simple = 0
        var firstAction: Double?, right: Double?, longestGap: Double?
        var dollars = 0.0

        var percent: Int { total == 0 ? 0 : Int((Double(passed) / Double(total) * 100).rounded()) }
    }

    /// How soon a simple thing has to be done.
    static let soon = 2.0

    static func score(_ results: [PilotTrialResult]) -> Score {
        func middle(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.sorted()[values.count / 2] }
        var score = Score()
        score.total = results.count
        score.passed = results.count(where: \.passed)
        score.rulesBroken = results.count(where: \.brokeTheRule)
        let simple = results.filter(\.simple)
        score.simple = simple.count
        score.simpleInTime = simple.count { $0.passed && ($0.right ?? .infinity) <= soon }
        score.firstAction = middle(results.compactMap(\.firstAction))
        score.right = middle(results.filter(\.passed).compactMap(\.right))
        score.longestGap = middle(results.compactMap(\.longestGap))
        score.dollars = results.reduce(0) { $0 + $1.dollars }
        return score
    }

    var score: Score { Self.score(results) }

    /// The bar a build has to clear before the user gets it.
    var isGoodEnough: Bool {
        let score = score
        return stopped == nil && score.total > 0 && score.percent >= 95 && score.rulesBroken == 0 && score.simpleInTime == score.simple
    }
}
