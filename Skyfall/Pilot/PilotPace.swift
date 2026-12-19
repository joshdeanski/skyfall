import CoreGraphics
import Foundation

/// What Jev sees when a job that goes to the end looks finished to Claude.
struct PilotAhead: Equatable, Sendable {
    var wayOn = 0.0, playing = 0.0, offers = 0.0, unfinished = 0.0

    /// Why it isn't over, for Claude; nil when it is. Leaning towards going on: stopping half way is the
    /// worse mistake, and the user can stop it any time.
    var notOver: String? {
        if playing >= PilotJev.yes {
            return "Not finished: something is still playing or loading. Watch it through with `let_them_read`, then go on to the end."
        }
        if wayOn >= 0.6 || offers >= PilotJev.yes || unfinished >= PilotJev.yes {
            return "Not finished: there's more of it ahead, and they want to be taken through it to the end. Go on to the next part, use `let_them_read` on each one, and only finish once there's no more or they say stop. Don't offer to carry on: carry on."
        }
        return nil
    }
}

/// What Jev sees when a job with a goal looks finished to Claude.
struct PilotGoalCheck: Equatable, Sendable {
    var reached = 0.0, offers = 0.0, unfinished = 0.0

    /// Why it isn't over, for Claude; nil when it is. Only a clear "not yet" counts: the user can stop
    /// it any time, but a goal that was reached shouldn't be argued with.
    func notOver(_ goal: String) -> String? {
        if reached >= PilotJev.yes { return nil }
        guard reached <= PilotJev.no || offers >= PilotJev.yes || unfinished >= PilotJev.yes else { return nil }
        return "Not finished: they asked for “\(goal)”, and that hasn't been reached yet. Keep at it, and don't hand it back to them: what you're missing is somewhere you haven't looked yet, such as the details or notes of the things involved or a list linked to them. When something has to happen first, such as someone else's turn or a reply, `expect` it with a long `within`, then go on. Finish only once it's reached, or they say stop."
    }

    /// Once Claude has been turned down twice in a row: whether it's giving up on one part of a job with
    /// many, and what to tell it then. It may leave that part, but not the job: Haiku stopped a run of
    /// fifteen parts at the second, over one it wouldn't do without a note it couldn't find (19 December 2026).
    func givesUp(_ goal: String) -> String? {
        guard reached <= PilotJev.no, unfinished >= PilotJev.yes || offers >= PilotJev.yes else { return nil }
        return "Not finished: they asked for “\(goal)”, and that hasn't been reached. If you can't do this part, leave it as it is and go on to the next part, or, if the next part comes by itself, `wait` for it. Don't end the job over one part: all the rest would be left undone."
    }
}

/// How a job goes, as Jev heard the requests: whether the user is being taken through something to
/// its end, or wants something to go on until they say stop, and whether they gave a time. Once heard,
/// it lasts the job. From it follow when the user gets time to read, and whether a finish is one.
///
/// Smaller models don't keep to "let them read each part" or "go to the end" however they're told
/// (18 December 2026, Haiku 5.5: a 15 s wait on a screen waiting for a click, cards flipped every
/// 2 s, and a stop half way with "say the word and I'll carry on"), so it's kept here, in code.
///
/// Like the rest of Pilot, nothing in here may name an app, a site or a kind of task.
struct PilotPace: Equatable, Sendable {
    /// A click, a key or a scroll: what moves something on to its next part.
    enum Turn: Equatable, Sendable {
        case click(CGPoint)
        case key(String)
        case scroll(String)

        /// The same button again, give or take where on it.
        func matches(_ other: Turn) -> Bool {
            switch (self, other) {
            case (.click(let a), .click(let b)): hypot(a.x - b.x, a.y - b.y) <= PilotPace.sameSpot
            case (.key(let a), .key(let b)): a.lowercased() == b.lowercased()
            case (.scroll(let a), .scroll(let b)): a == b
            default: false
            }
        }
    }

    /// Points apart that still count as the same button.
    static let sameSpot: CGFloat = 20
    /// A finish is turned down this often in a row, with nothing done in between. Then it stands, so a
    /// wrong doubt can't keep a job going for ever.
    static let mostRefusals = 2

    /// Taking the user through something, part by part, to its end.
    var walksThrough = false
    /// Going on until the user says stop.
    var untilStopped = false
    /// Kept at until something is reached, in the user's words. nil when the job has no such goal.
    var goal: String?
    /// Whether the user gave a length of time or how often. nil when that couldn't be told.
    var timeGiven: Bool?
    /// Something has come up since the user last had time to read.
    var unread = false
    /// The parts have begun: there has been time to read one, or a turn has come again.
    var inside = false
    /// What has moved things on so far, to know a page turn when it comes again.
    var turns: [Turn] = []
    /// Finishes turned down since something was last done, and in all.
    var refused = 0, refusedInAll = 0

    var keepsGoing: Bool { walksThrough || untilStopped || goal != nil }

    /// What Jev made of one request (`said`). Only a clear yes changes the job.
    mutating func heard(walk: Double, untilStop: Double, timed: Double, toEnd: Double = 0, said: String = "") {
        if walk >= PilotJev.yes { walksThrough = true }
        if untilStop >= PilotJev.yes { untilStopped = true }
        if toEnd >= PilotJev.yes, goal == nil, !said.isEmpty { goal = Self.aim(of: said) }
        // A clear yes: "if it looks stuck, wait a few seconds" was heard as 0.54, and every wait Haiku chose
        // for itself, 3 to 5 s after each click, was kept in a timed job (19 December 2026).
        if timed >= PilotJev.yes { timeGiven = true } else if timeGiven == nil { timeGiven = false }
    }

    /// What a command would move on, if anything. `point` is where a click goes, on the screen.
    static func turn(_ command: PilotCommand, at point: CGPoint?) -> Turn? {
        switch command {
        case .click: point.map(Turn.click)
        case .key(let keys): .key(keys)
        case .scroll(let direction, _, _): .scroll(direction.rawValue)
        default: nil
        }
    }

    func isRepeat(_ turn: Turn) -> Bool { turns.contains { $0.matches(turn) } }

    /// Whether the user first gets time to read what the last action brought up. Before the parts have
    /// begun, only a turn that comes again counts: the clicks that get there are no part of it.
    func readsFirst(_ turn: Turn?) -> Bool {
        guard walksThrough, unread, let turn else { return false }
        return inside || isRepeat(turn)
    }

    /// A wait of a length the model picked, when the user gave none, is no fixed wait. While taking
    /// them through something it's time to read; otherwise it ends once the screen changes, and soon if
    /// nothing does: 3 to 5 s after nearly every click took a quarter of a timed task (19 December 2026).
    func replacing(_ command: PilotCommand) -> PilotCommand {
        guard case .hold(let seconds, _) = command, timeGiven == false else { return command }
        return walksThrough ? .watch : .wait(milliseconds: Int(min(seconds, Self.longestPickedWait) * 1000))
    }

    /// The longest a wait the model chose for itself lasts when nothing on screen changes, in seconds.
    static let longestPickedWait: Double = 2

    /// Whether a finish that gives up on part of a job with a goal may still be turned down, once two in
    /// a row have been: Claude is then told it may leave that part, but not the job.
    var mayPushOn: Bool {
        goal != nil && !walksThrough && !untilStopped && refused < Self.mostPushesOn && refusedInAll < Self.mostRefusalsOnTheWay
    }

    /// Whether a finish may still be turned down.
    var mayRefuse: Bool {
        // Getting to a goal can take many more steps than a tour has parts, each a chance to stop early.
        let most = walksThrough || untilStopped ? Self.mostRefusalsInAll : Self.mostRefusalsOnTheWay
        return keepsGoing && refused < Self.mostRefusals && refusedInAll < most
    }

    mutating func refuse() {
        refused += 1
        refusedInAll += 1
    }

    /// After a command has been carried out. Anything done, waiting included, is a new chance to finish.
    mutating func did(_ command: PilotCommand, turn: Turn?) {
        refused = 0
        if case .watch = command {
            unread = false
            inside = true
            return
        }
        guard command.isInput, walksThrough else { return }
        unread = true
        if let turn {
            if isRepeat(turn) { inside = true } else { turns.append(turn) }
        }
    }

    /// Finishes turned down in all, in one job: the last stop, should Jev keep seeing more that isn't there.
    static let mostRefusalsInAll = 8
    /// The same for a job with a goal. A job of many parts was down 6 after two of fifteen (19 December 2026).
    static let mostRefusalsOnTheWay = 60
    /// Finishes in a row that give up on a part, turned down before one stands.
    static let mostPushesOn = 5
    /// How often Skyfall has waited for something new in the part of the job Claude gave up on. Back to
    /// 0 when a new part comes up.
    var leftPart = 0
    /// Times in one part that a little news, such as a line that came up, is handed back to Claude
    /// before only a new part is.
    static let mostLittleNews = 3
    /// How long something playing or loading is watched before reading starts anyway.
    static let longestPlaying = 60.0

    // MARK: Reading

    /// Words a second for text on a screen: short lines, skimmed. 4.5 felt slow on a tour of cards (18 December 2026).
    static let wordsPerSecond = 6.0
    static let shortestRead = 1.5, longestRead = 8.0
    /// How long a click takes to bring up what it leads to, before it can be read.
    static let transition = 1.5

    static func readingTime(words: Int) -> Double {
        min(max(Double(words) / wordsPerSecond, shortestRead), longestRead)
    }

    /// Words worth reading in a line of text read off the screen. A single letter or figure on its own
    /// is more often a picture read as text than a word.
    static func words(in line: String) -> Int {
        line.split(whereSeparator: \.isWhitespace).filter { $0.filter { $0.isLetter || $0.isNumber }.count >= 2 }.count
    }

    /// Words to read in lines that are new on the screen. A line with fewer than two words is a label
    /// or a heading, or something moving read as text: it takes no time to speak of.
    static func newWords(in lines: Set<String>) -> Int {
        lines.map(words(in:)).filter { $0 >= 2 }.reduce(0, +)
    }

    /// A line as it's compared with what was there before.
    static func plain(_ line: String) -> String {
        line.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: What a request is for

    /// What a request is for, to say back to Claude and to check against: its first line, and of a long
    /// one only the first sentences. A request quoted back whole, with everything it allowed, read to Haiku
    /// as the same instructions pushed on it again without a yes, and it stopped (19 December 2026).
    static func aim(of said: String) -> String {
        let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? text
        guard line.count > longestAim else { return line }
        var kept = ""
        line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { sentence, _, _, stop in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespaces), !sentence.isEmpty else { return }
            if !kept.isEmpty, kept.count + sentence.count + 1 > longestAim { stop = true; return }
            kept = kept.isEmpty ? sentence : kept + " " + sentence
        }
        return kept.count > longestAim ? String(kept.prefix(longestAim - 1)) + "…" : kept
    }

    static let longestAim = 240

    // MARK: News while waiting

    /// How often the screen is read through a long wait.
    static let readEvery: Duration = .seconds(1)
    /// New words on the screen that make news: a message or a new page, not a misread word or a label.
    static let newsWords = 3
    /// New words that make a new part of a job: a page of its own, not a line on the same one.
    static let nextPartWords = 8

    /// The words of a line read off the screen, as they're compared through a wait: without figures, so
    /// a clock or a count going on is nothing new.
    static func steadyWords(_ line: String) -> [String] {
        line.lowercased().split(whereSeparator: \.isWhitespace).map { word in
            String(word.filter { !$0.isNumber }).trimmingCharacters(in: .punctuationCharacters.union(.symbols))
        }.filter { $0.filter(\.isLetter).count >= 2 }
    }

    /// Lines in `now` with words that were nowhere in `before`, and how many such words there are. A
    /// word misread, or a line read in two pieces, brings nothing new.
    static func news(_ now: [String], since before: [String]) -> (lines: [String], words: Int) {
        var known = Set(before.flatMap(steadyWords)), lines: [String] = [], count = 0
        for line in now {
            let words = steadyWords(line)
            let new = Set(words).subtracting(known)
            guard words.count >= 2, !new.isEmpty else { continue }
            lines.append(line.trimmingCharacters(in: .whitespaces))
            count += new.count
            known.formUnion(new)
        }
        return (lines, count)
    }
}
