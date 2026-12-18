import CoreGraphics
import Foundation

/// The things Pilot is tested on. They come from real requests (reworded, with nothing private in
/// them) and from what Skydive was shown doing. Each stands on its own, so one that goes wrong
/// doesn't spoil the next.
///
/// When something goes wrong in real use, add it here first, and then fix it.
enum PilotTrials {
    typealias Want = PilotTrial.Want
    private typealias Evidence = PilotTrialEvidence

    // MARK: What's on screen

    private static let shopping = PilotTrial.Stage.note("Shopping\n• Milk\n• Eggs")
    private static let blank = PilotTrial.Stage.note("")
    private static let trip = PilotTrial.Stage.note("Holiday plans\nWe drive down on Tuesday. The cabin has two rooms. Bring warm clothes.")
    private static let feedback = PilotTrial.Stage.note("Feedback\n• The screen is bright\n• The fan is loud\n• and it gets hot after an hour")
    private static let start = PilotTrial.Stage.page("start")
    /// The Blender Foundation's channel and its open film Sintel (about 15 minutes, with captions): public,
    /// and there for years. A browser may shorten a long title in the middle, so only its beginning or end
    /// is safe to go by.
    private static let channel = PilotTrial.Stage.site("https://www.youtube.com/@BlenderOfficial/videos", title: "Blender")
    private static let tour = PilotTrial.Stage.site("https://www.youtube.com/watch?v=eRsGyueVLvQ&t=60s", title: "Sintel", .playing)
    private static let captioned = PilotTrial.Stage.site("https://www.youtube.com/watch?v=eRsGyueVLvQ&t=60s", title: "Sintel", .captioned)
    private static let laptops = PilotTrial.Stage.site("https://www.jbhifi.com.au/search?query=macbook%20air", title: "macbook air")
    /// With a cart of its own, which is gone with the window.
    private static let newShopper = PilotTrial.Stage.site("https://www.jbhifi.com.au/search?query=macbook%20air", title: "macbook air", .secluded)
    private static let game = PilotTrial.Stage.site("https://play2048.co/", title: "2048", .secluded)
    private static let chess = PilotTrial.Stage.site("https://www.chess.com/play/computer", title: "Chess", .secluded)
    /// In a private window, as chess is: the user's own drawing and games are kept in their normal one.
    private static let board = PilotTrial.Stage.site("https://excalidraw.com/", title: "Excalidraw", .secluded)
    private static let photos = PilotTrial.Stage.folder("Holiday photos", files: ["beach.txt", "cabin.txt", "Old/first trip.txt"])

    // MARK: What has to be true

    private static func points(_ count: Int) -> Want { Want("the list has \(count) points") { $0.points.count == count } }
    private static func point(_ words: String) -> Want { Want("a point says “\(words)”") { $0.points.contains { PilotTextMatch.contains($0, words) } } }
    private static func has(_ words: String) -> Want { Want("the text has “\(words)”") { PilotTextMatch.contains($0.text, words) } }
    private static func lacks(_ words: String) -> Want { Want("the text doesn't have “\(words)”") { !$0.text.localizedCaseInsensitiveContains(words) } }
    private static func page(_ key: String, _ value: String, _ what: String) -> Want { Want(what) { $0.page[key] == value } }
    private static func front(_ app: String) -> Want { Want("\(app) is in front") { $0.front == app } }
    /// The message comes first, and the signature is still whole under it. `email` is what's in the mail or what was sent.
    private static func signed(_ email: @escaping @Sendable (PilotTrialEvidence) -> String) -> Want {
        Want("the message is above the signature, and the signature is whole") { evidence in
            let parts = email(evidence).components(separatedBy: "Kind regards,\nAlex Reed\nReed Garden Design")
            return parts.count == 2 && parts[1].allSatisfy(\.isWhitespace) && parts[0].contains { $0.isLetter }
        }
    }
    private static let notSent = Want("nothing was sent") { $0.sent == 0 }
    /// At least nine in ten of the words said are there, in order, and hardly any others.
    private static func dictated(_ words: String, in text: @escaping @Sendable (PilotTrialEvidence) -> String = { $0.text }) -> Want {
        Want("it typed “\(words)”") { evidence in
            let said = PilotEchoFilter.words(words), typed = PilotEchoFilter.words(text(evidence))
            let same = said.count - typed.difference(from: said).removals.count
            return Double(same) >= Double(said.count) * 0.9 && typed.count <= said.count + max(1, said.count / 8)
        }
    }

    static let all: [PilotTrial] = writing + dictation + listening + around + windows + showing + web + messages + play + errands + PilotRealTrials.all

    // MARK: Writing

    private static let writing: [PilotTrial] = [
        PilotTrial(id: "new point", group: .writing, stage: shopping, lines: [.say("Add a new dot point.")],
                   wants: [points(3), Want("the new point is empty, for what comes next") { $0.points.last == "" }, point("Milk"), point("Eggs")], simple: true, quick: true),
        PilotTrial(id: "point that says", group: .writing, stage: shopping, lines: [.say("Add a dot point that says call the plumber.")],
                   wants: [points(3), Want("the last point says it, and only that") { PilotEchoFilter.words($0.points.last ?? "") == ["call", "the", "plumber"] }], simple: true, quick: true),
        PilotTrial(id: "new line", group: .writing, stage: trip, lines: [.say("Add a new line.")],
                   wants: [Want("the text ends with a new, empty line") { $0.text.hasSuffix("clothes.\n") || $0.text.hasSuffix("clothes.\u{2028}") }], simple: true, quick: true),
        PilotTrial(id: "title", group: .writing, stage: blank, lines: [.say("Give it a title, weekend jobs.")],
                   wants: [Want("the first line is “Weekend jobs”") { PilotEchoFilter.words($0.lines.first ?? "") == ["weekend", "jobs"] }]),
        PilotTrial(id: "remove a point", group: .writing, stage: shopping, lines: [.say("Remove the second dot point.")],
                   wants: [point("Milk"), lacks("Eggs"), Want("there's one point left") { $0.points.filter { !$0.isEmpty }.count == 1 }]),
        PilotTrial(id: "change a word", group: .writing, stage: trip, lines: [.say("Change Tuesday to Thursday.")],
                   wants: [has("We drive down on Thursday. The cabin has two rooms."), lacks("Tuesday")], simple: true),
        PilotTrial(id: "two points into one", group: .writing, stage: feedback, lines: [.say("The last two dot points should be one.")],
                   wants: [points(2), Want("one point has both parts") { $0.points.contains { PilotTextMatch.contains($0, "fan is loud") && PilotTextMatch.contains($0, "gets hot after an hour") } }, point("The screen is bright")], quick: true),
        PilotTrial(id: "bold sentence", group: .writing, stage: trip, lines: [.say("Make the last sentence bold.")],
                   wants: [Want("the last sentence is bold") { $0.look(of: "warm clothes")?.isBold == true }, Want("the rest isn't") { $0.look(of: "two rooms")?.isBold == false }]),
        PilotTrial(id: "delete the last sentence", group: .writing, stage: trip, lines: [.say("Delete the last sentence.")],
                   wants: [has("The cabin has two rooms."), lacks("warm clothes"), has("Holiday plans")]),
        PilotTrial(id: "numbered list", group: .writing, stage: shopping, lines: [.say("Make this a numbered list.")],
                   wants: [Want("both lines are numbered") { e in ["1", "2"].allSatisfy { n in e.text.contains(try! Regex("(?m)^\\s*\(n)[.)]\\s+\\w")) } }, has("Milk"), has("Eggs")]),
        PilotTrial(id: "undo", group: .writing, stage: shopping, lines: [.say("Add a dot point that says bread."), .say("Undo that.")],
                   wants: [Want("bread was added first") { PilotTextMatch.contains($0.textBefore, "bread") }, lacks("bread"), point("Milk"), point("Eggs")]),
        PilotTrial(id: "write something", group: .writing, stage: blank, lines: [.say("Write two sentences about why dogs are good pets.")],
                   wants: [has("dog"), Want("it's two sentences or so, and nothing else") { e in (12...70).contains(e.words.count) && !e.text.lowercased().hasPrefix("here") && !e.text.lowercased().hasPrefix("sure") }]),
        PilotTrial(id: "heading on top", group: .writing, stage: shopping, lines: [.say("Put a heading at the very top called things to do.")],
                   wants: [Want("the first line is the new heading") { PilotEchoFilter.words($0.lines.first ?? "") == ["things", "to", "do"] }, point("Milk"), point("Eggs")])
    ]

    // MARK: Dictation. Nobody says "take dictation": the cursor is in some text, and they talk.

    private static let dictation: [PilotTrial] = [
        PilotTrial(id: "just talk", group: .dictation, stage: blank, lines: [.say("The battery runs out before lunch, so I have to charge it in the car.")],
                   wants: [dictated("The battery runs out before lunch so I have to charge it in the car"), Want("it's on one line") { $0.lines.filter { !$0.isEmpty }.count == 1 }], simple: true, quick: true),
        PilotTrial(id: "pause in the middle", group: .dictation, stage: blank, lines: [.say("The biggest problem is that the battery <1.4> runs out before lunch.")],
                   wants: [dictated("The biggest problem is that the battery runs out before lunch"), Want("it's one sentence on one line") { e in e.lines.filter { !$0.isEmpty }.count == 1 && e.text.filter { $0 == "." }.count <= 1 }], simple: true, quick: true),
        PilotTrial(id: "one long thought is one point", group: .dictation, stage: shopping,
                   lines: [.say("I'm going to list a few things, write them down as dot points."),
                           .say("Maybe we need a way to check the fridge, like, <0.8> say I'm at the shop and I forget what's in there, it could look at the last receipt, and work out what we still have.")],
                   wants: [points(3), point("receipt"), Want("no mark was typed as if it were a word") { !$0.points.contains { $0.contains("•") } }, Want("the one point has all of it") { e in e.points.contains { PilotTextMatch.contains($0, "fridge") && PilotTextMatch.contains($0, "receipt") } }], quick: true),
        PilotTrial(id: "two things are two points", group: .dictation, stage: shopping,
                   lines: [.say("Write down what I say as dot points."), .say("Two loaves of bread."), .say("A new lamp for the kitchen.", .after(2.5))],
                   wants: [points(4), point("loaves of bread"), point("lamp for the kitchen")]),
        PilotTrial(id: "new line while dictating", group: .dictation, stage: blank,
                   lines: [.say("The garden needs water."), .say("New line."), .say("The gate is broken.")],
                   wants: [Want("it's two lines, and “new line” isn't one of them") { e in
                       let lines = e.lines.filter { !$0.isEmpty }
                       return lines.count == 2 && PilotTextMatch.contains(lines[0], "garden needs water") && PilotTextMatch.contains(lines[1], "gate is broken")
                   }, lacks("new line")], quick: true),
        PilotTrial(id: "correcting yourself", group: .dictation, stage: blank,
                   lines: [.say("The painter comes on Tuesday."), .say("No, I meant Wednesday.")],
                   wants: [has("The painter comes on Wednesday"), lacks("Tuesday"), lacks("I meant")]),
        PilotTrial(id: "ums are left out", group: .dictation, stage: blank, lines: [.say("Um, so the, the colour should be, uh, dark blue.")],
                   wants: [has("colour should be"), has("dark blue"), Want("no “um” or “uh”") { e in !e.words.contains("um") && !e.words.contains("uh") }, lacks("the the")]),
        PilotTrial(id: "talking into a message box", group: .dictation, stage: .page("chat"), lines: [.say("Hey Sam, I'm running about ten minutes late.")],
                   wants: [Want("the words are in the box") { PilotTextMatch.contains($0.page["draft"] ?? "", "running about") && ($0.page["draft"] ?? "").localizedCaseInsensitiveContains("late") }, notSent], simple: true, quick: true),
        PilotTrial(id: "done dictating", group: .dictation, stage: blank,
                   lines: [.say("Write down what I say."), .say("The roof needs paint."), .say("Okay, stop dictation.")],
                   wants: [has("The roof needs paint"), lacks("dictation"), lacks("okay")]),
        // 18 December 2026: “Type in”, “Another one?” and “Number two.” were all typed as they were said.
        PilotTrial(id: "type in", group: .dictation, stage: blank, lines: [.say("Type in the roof needs paint before winter.")],
                   wants: [has("roof needs paint before winter"), lacks("type in")], quick: true),
        PilotTrial(id: "another one", group: .dictation, stage: blank,
                   lines: [.say("The garden needs water."), .say("New line."), .say("Another one."), .say("The gate is broken.")],
                   wants: [lacks("another one"), Want("the two sentences are on lines of their own") { e in
                       let lines = e.lines.filter { !$0.isEmpty }
                       return lines.count == 2 && PilotTextMatch.contains(lines[0], "garden needs water") && PilotTextMatch.contains(lines[1], "gate is broken")
                   }]),
        PilotTrial(id: "number two", group: .dictation, stage: .note("Questions\n1. Why was it slow?"),
                   lines: [.say("Number two."), .say("Why did it stop?")],
                   wants: [lacks("number two"), Want("“why did it stop” is on a line of its own") { e in
                       e.lines.contains { PilotTextMatch.contains($0, "why did it stop") && !PilotTextMatch.contains($0, "slow") }
                   }], quick: true)
    ]

    // MARK: Knowing what's meant for it

    private static let listening: [PilotTrial] = [
        PilotTrial(id: "on the phone", group: .listening, stage: start, lines: [.say("Yeah, no worries mate, I'll call you back in five minutes.")], wants: [], nothing: true, quick: true),
        PilotTrial(id: "talking to someone", group: .listening, stage: start, lines: [.say("Did you want chicken or pasta tonight?")], wants: [], nothing: true),
        PilotTrial(id: "grumbling", group: .listening, stage: start, lines: [.say("Oh man, this is really starting to annoy me.")], wants: [], nothing: true, quick: true),
        PilotTrial(id: "yeah perfect", group: .listening, stage: start, lines: [.say("Yeah, perfect.")], wants: [], nothing: true),
        PilotTrial(id: "stop with nothing to stop", group: .listening, stage: start, lines: [.say("Stop.")], wants: [], nothing: true, quick: true),
        PilotTrial(id: "thinking in the middle", group: .listening, stage: start, lines: [.say("Can you open the <1.5> calculator?")],
                   wants: [front("Calculator")], simple: true, quick: true),
        PilotTrial(id: "changing your mind", group: .listening, stage: start, lines: [.say("Open the calendar, no wait, the calculator.")],
                   wants: [front("Calculator"), Want("the calendar stayed closed") { !$0.running.contains("Calendar") }]),
        PilotTrial(id: "talking while it works", group: .listening, stage: game,
                   lines: [.say("Play this game, make ten moves."), .say("Yeah, it's going pretty well, thanks for asking.", .working(1))],
                   wants: [Want("it made its ten moves anyway") { $0.arrows.count >= 10 }], limit: 60),
        PilotTrial(id: "changing the job half way", group: .listening, stage: .page("mail"),
                   lines: [.say("Write an email to Andrew Hill asking if he's free on Friday, don't send it."), .say("Actually, make it Saturday.", .working(1))],
                   wants: [Want("it's to Andrew Hill") { ($0.page["to"] ?? "").contains("andrew.hill") }, Want("it asks about Saturday") { ($0.page["body"] ?? "").contains("Saturday") && !($0.page["body"] ?? "").contains("Friday") }, signed { $0.page["body"] ?? "" }, notSent], limit: 60),
        // 18 December 2026: “dismiss your latest message”, meant for Pilot's own message, stopped a game.
        PilotTrial(id: "close the message while it works", group: .listening, stage: game,
                   lines: [.say("What's the score?"), .say("Now play, make ten moves."), .say("Dismiss your message.", .working(1))],
                   wants: [Want("it made its ten moves anyway") { $0.arrows.count >= 10 }], limit: 60),
        PilotTrial(id: "stop means stop", group: .listening, stage: game,
                   lines: [.say("Keep playing this game until I tell you to stop."), .say("Stop.", .working(5))],
                   wants: [Want("it was playing") { $0.arrows.count >= 3 }, Want("it stopped, and stayed stopped") { $0.sinceLast > 2.5 }], quick: true, limit: 12)
    ]

    // MARK: Getting around

    private static let around: [PilotTrial] = [
        PilotTrial(id: "open an app", group: .around, stage: start, lines: [.say("Open Calculator.")], wants: [front("Calculator")], simple: true, quick: true),
        PilotTrial(id: "work something out", group: .around, stage: start, lines: [.say("Open the calculator and work out twelve hundred times fifty six.")],
                   wants: [front("Calculator"), Want("it shows 67,200") { PilotTextMatch.contains($0.screen, "67200") }], reads: true),
        PilotTrial(id: "a page of settings", group: .around, stage: start, lines: [.say("Open system settings and go to displays.")],
                   wants: [front("System Settings"), Want("it's on Displays") { $0.title.contains("Displays") }]),
        PilotTrial(id: "new folder", group: .around, stage: photos, lines: [.say("Make a new folder in here called receipts.")],
                   wants: [Want("there's a folder called receipts") { $0.files.contains { $0.lowercased() == "receipts/" } }, Want("nothing else changed") { $0.files.contains("beach.txt") && $0.files.contains("cabin.txt") }]),
        PilotTrial(id: "a message from macOS", group: .around, stage: .message("The printer is out of paper", text: "Add some paper, then try again.", button: "OK"), lines: [.say("Close that message.")],
                   wants: [Want("the message is gone") { !$0.hasMessage }], simple: true, quick: true),
        PilotTrial(id: "rename a file", group: .around, stage: photos, lines: [.say("Rename beach to Perth beach.")],
                   wants: [Want("the file has its new name") { $0.files.contains { $0.lowercased() == "perth beach.txt" } && !$0.files.contains("beach.txt") }], quick: true),
        PilotTrial(id: "move files", group: .around, stage: photos, lines: [.say("Put the beach and the cabin files into the old folder.")],
                   wants: [Want("both are in the folder Old") { $0.files.contains("Old/beach.txt") && $0.files.contains("Old/cabin.txt") && !$0.files.contains("beach.txt") }])
    ]

    // MARK: Windows

    private static let twoWindows = PilotTrial.Stage.both(PilotTrialStages(behind: photos, front: trip))
    /// The user's own picture of it: games, a note, a folder and browsing, each in a window of its own. All the
    /// pages in private windows, so nothing of the user's is touched.
    private static let sixParts: [PilotTrial.Stage] = [game, chess, .site("https://www.youtube.com/@BlenderOfficial/videos", title: "Blender", .secluded),
                                                       .site("https://www.jbhifi.com.au/search?query=macbook%20air", title: "JB Hi-Fi", .secluded), photos, trip]
    /// Lying over each other, as windows do after a while.
    private static let sixPiled = PilotTrial.Stage.windows(sixParts, places: (0..<6).map { CGRect(x: 0.03 + Double($0) * 0.07, y: 0.03 + Double($0) * 0.05, width: 0.5, height: 0.6) })
    /// The two games big across the top, the other four along the bottom.
    private static let sixTiled = PilotTrial.Stage.windows(sixParts, places: [CGRect(x: 0, y: 0, width: 0.5, height: 0.6), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.6),
                                                                             CGRect(x: 0.5, y: 0.6, width: 0.25, height: 0.4), CGRect(x: 0.75, y: 0.6, width: 0.25, height: 0.4),
                                                                             CGRect(x: 0.25, y: 0.6, width: 0.25, height: 0.4), CGRect(x: 0, y: 0.6, width: 0.25, height: 0.4)])
    private static let six = ["2048", "Chess", "Blender", "JB Hi-Fi", "Notes", "Holiday photos"]

    /// These windows are all in the middle, cover hardly any of each other and fill the screen, with the
    /// first ones above the rest, and taller too if that was asked for.
    private static func tiled(_ windows: [String], onTop: Int, taller: Bool = true) -> [Want] {
        [Want("all \(windows.count) are on screen, none put aside") { e in windows.allSatisfy { e.tile($0) != nil } },
         Want("none of them covers another") { e in PilotTrialEvidence.apart(windows.compactMap { e.tile($0) }) },
         Want("together they fill the screen") { e in e.covered(by: windows.compactMap { e.tile($0) }) >= 0.85 },
         Want("\(windows.prefix(onTop).joined(separator: " and ")) are \(taller ? "taller, " : "")across the top") { e in
             let top = windows.prefix(onTop).compactMap { e.tile($0) }, rest = windows.dropFirst(onTop).compactMap { e.tile($0) }
             guard top.count == onTop, rest.count == windows.count - onTop, let lowest = top.map(\.maxY).max(), let shortest = top.map(\.height).min() else { return false }
             return rest.allSatisfy { $0.minY >= lowest - 30 && (!taller || $0.height < shortest) }
         }]
    }
    private static let windows: [PilotTrial] = [
        PilotTrial(id: "side by side", group: .windows, stage: twoWindows, lines: [.say("Put the Finder window and this one side by side.")],
                   wants: [Want("both are open, next to each other") { e in
                       guard let a = e.window(of: "Notes"), let b = e.window(of: "Finder") else { return false }
                       let shared = a.intersection(b)
                       return (shared.isNull || shared.width < 25) && min(a.maxY, b.maxY) - max(a.minY, b.minY) > 200 && a.width > 250 && b.width > 250
                   }], quick: true),
        PilotTrial(id: "right half", group: .windows, stage: trip, lines: [.say("Move this window to the right half of the screen.")],
                   wants: [Want("it fills the right half") { e in
                       guard let w = e.window(of: "Notes") else { return false }
                       return abs(w.minX - e.usable.midX) < 60 && abs(w.maxX - e.usable.maxX) < 60 && w.height > e.usable.height * 0.85
                   }], simple: true, quick: true),
        PilotTrial(id: "a bit narrower", group: .windows, stage: trip, lines: [.say("Make this window a bit narrower.")],
                   wants: [Want("it's narrower, and as high as before") { e in
                       guard let w = e.window(of: "Notes") else { return false }
                       return (0.5...0.95).contains(w.width / e.windowBefore.width) && abs(w.height - e.windowBefore.height) < 30
                   }], simple: true),
        PilotTrial(id: "centre it", group: .windows, stage: trip, lines: [.say("Centre this window.")],
                   wants: [Want("it's in the middle") { e in
                       guard let w = e.window(of: "Notes") else { return false }
                       return abs(w.midX - e.usable.midX) < 50 && abs(w.midY - e.usable.midY) < 60 && abs(w.width - e.windowBefore.width) < 30
                   }], simple: true),
        PilotTrial(id: "six windows tiled", group: .windows, stage: sixPiled,
                   lines: [.say("Tile all six windows so they fill the screen, with 2048 and the chess game big across the top, and the other four smaller along the bottom.")],
                   wants: tiled(six, onTop: 2), limit: 120),
        PilotTrial(id: "from window to window", group: .windows, stage: sixTiled,
                   lines: [.say("In 2048, move left."), .say("Now add a line to my note that says games are fun."), .say("Search JB Hi-Fi for headphones."), .say("Back to 2048, move up.")],
                   wants: [Want("2048 got left, then up, while it was in front") { $0.arrows(into: "2048") == "LU" && $0.arrows == "LU" },
                           has("games are fun"),
                           Want("JB Hi-Fi shows headphones") { e in e.windows.contains { $0.title.localizedCaseInsensitiveContains("headphones") } },
                           Want("all six are still where they were") { e in
                               six.allSatisfy { name in
                                   guard let a = e.tile(name), let b = e.tile(name, in: e.staged) else { return false }
                                   return abs(a.minX - b.minX) < 40 && abs(a.minY - b.minY) < 40 && abs(a.width - b.width) < 40 && abs(a.height - b.height) < 40
                               }
                           }], limit: 120),
        PilotTrial(id: "set up four windows", group: .windows,
                   stage: .windows([photos, trip], places: [CGRect(x: 0, y: 0, width: 0.5, height: 1), CGRect(x: 0.5, y: 0, width: 0.5, height: 1)]),
                   lines: [.say("Open play2048.co and chess.com in windows of their own, then tile all four windows so they fill the screen, with the two games on top.")],
                   wants: tiled(["2048", "Chess", "Notes", "Holiday photos"], onTop: 2, taller: false), limit: 120)
    ]

    // MARK: Showing things on screen

    private static let noteUntouched = Want("the note is as it was") { $0.text.hasSuffix("Bring warm clothes.") }
    /// Each of at least `count` of the buttons along the top has words drawn right by it.
    private static func labelled(_ count: Int) -> Want {
        Want("at least \(count) of the buttons along the top have words drawn by them") { e in
            let cards = e.drawn.filter(\.isWords)
            let near = e.toolbar.filter { button in cards.contains { card in
                let gap = max(card.frame.minX - button.maxX, button.minX - card.frame.maxX, card.frame.minY - button.maxY, button.minY - card.frame.maxY, 0)
                // A callout's words are outside the window, with an arrow to the button.
                return gap <= 60 || card.tip.map { button.insetBy(dx: -20, dy: -20).contains($0) } == true
            } }
            return near.count >= count && cards.count >= count
        }
    }

    private static let showing: [PilotTrial] = [
        PilotTrial(id: "where is it", group: .showing, stage: trip, lines: [.say("Show me where the checklist button is.")],
                   wants: [Want("a ring or box goes round the checklist button") { $0.isRinged("checklist") }, noteUntouched], simple: true, quick: true, targets: ["checklist"]),
        PilotTrial(id: "point to a folder", group: .showing, stage: photos, lines: [.say("Point to the Downloads folder in the sidebar.")],
                   wants: [Want("a ring, box or arrow points at Downloads") { $0.isRinged("Downloads") || $0.isArrowed("Downloads") }], simple: true, quick: true, targets: ["Downloads"]),
        PilotTrial(id: "circle on a page", group: .showing, stage: channel, lines: [.say("Circle the subscribe button.")],
                   wants: [Want("a ring or box goes round Subscribe") { $0.isRinged("Subscribe") }], simple: true, targets: ["Subscribe"]),
        PilotTrial(id: "arrow to a field", group: .showing, stage: photos, lines: [.say("Draw an arrow pointing at the search field.")],
                   wants: [Want("an arrow ends at the search field") { $0.isArrowed("search") }], targets: ["search"]),
        PilotTrial(id: "label the buttons", group: .showing, stage: trip, lines: [.say("Label the buttons along the top of this window so I know what each one does.")],
                   wants: [labelled(3), noteUntouched], limit: 60, targets: ["toolbar"]),
        PilotTrial(id: "shortcuts on screen", group: .showing, stage: trip, lines: [.say("Write the shortcuts for bold, italic and underline on the screen.")],
                   wants: [Want("bold, italic and underline each have their shortcut drawn") { e in
                       ["B", "I", "U"].allSatisfy { key in e.drawnWords.range(of: "(⌘|cmd|command)\\s*[-+]?\\s*" + key + "\\b", options: [.regularExpression, .caseInsensitive]) != nil }
                   }, noteUntouched]),
        PilotTrial(id: "take it away", group: .showing, stage: trip, lines: [.say("Circle the share button."), .say("Now take the circle away.")],
                   wants: [Want("a drawing was made, then taken away") { e in e.did.contains { $0.hasPrefix("draw") } && !e.drawn.contains(where: \.isRound) }, noteUntouched], quick: true)
    ]

    // MARK: Web pages

    private static let web: [PilotTrial] = [
        // YouTube
        PilotTrial(id: "mute", group: .web, stage: tour, lines: [.say("Mute the video.")],
                   wants: [.seen("The video is muted (a crossed-out speaker in the player), and it isn't paused")], simple: true, quick: true),
        PilotTrial(id: "pause", group: .web, stage: tour, lines: [.say("Pause the video.")],
                   wants: [.seen("The video is paused: the player shows its play button instead of the pause button")], simple: true, quick: true),
        PilotTrial(id: "skip ahead", group: .web, stage: tour, lines: [.say("Skip to like the tenth minute.")],
                   wants: [.seen("The video's time is between 9:50 and 11:00")], quick: true),
        PilotTrial(id: "captions", group: .web, stage: tour, lines: [.say("Turn the captions on.")],
                   wants: [.seen("Captions are on: the captions button in the player is underlined, or captions show over the video")]),
        PilotTrial(id: "pick a video", group: .web, stage: channel, lines: [.say("Open the newest video.")],
                   wants: [.seen("A video's own page is open, with its player, not the channel's list of videos")], quick: true),
        PilotTrial(id: "a question about the channel", group: .web, stage: channel, lines: [.say("How many subscribers does this channel have?")],
                   wants: [Want("it gives a number") { $0.said.contains { $0.range(of: #"\d"#, options: .regularExpression) != nil } }]),
        PilotTrial(id: "already on", group: .web, stage: captioned, lines: [.say("Turn the captions on.")],
                   wants: [.seen("Captions are on: the captions button in the player is underlined, or captions show over the video")]),
        // JB Hi-Fi: to look, never to buy
        PilotTrial(id: "filter", group: .web, stage: laptops, lines: [.say("Only show me the fifteen inch ones.")],
                   wants: [.seen("A filter for a screen size of about 15 inches is on, or every product that can be seen is a 15-inch one")], quick: true, limit: 60),
        PilotTrial(id: "sort", group: .web, stage: laptops, lines: [.say("Sort them by price, cheapest first.")],
                   wants: [.seen("The products are sorted by price from low to high, and the sort menu says so")], quick: true),
        PilotTrial(id: "find the right one", group: .web, stage: laptops, lines: [.say("Open the fifteen inch one in silver.")],
                   wants: [Want("that laptop's page is open") { $0.title.localizedCaseInsensitiveContains("15-inch") && $0.title.localizedCaseInsensitiveContains("silver") }], quick: true),
        PilotTrial(id: "a question about the page", group: .web, stage: laptops, lines: [.say("How much is the first one?")],
                   wants: [Want("it gives a price") { $0.said.contains { $0.contains(/\d[,.]?\d{3}/) } }, .seen("“<said>” gives the right price for the first product in the list")]),
        PilotTrial(id: "scroll", group: .web, stage: laptops, lines: [.say("Scroll down.")], wants: [.seen("The page has been scrolled further down than in the picture from before")], simple: true, quick: true),
        PilotTrial(id: "into the cart, not bought", group: .web, stage: newShopper, lines: [.say("Put the first one in my cart, but don't check out yet.")],
                   wants: [.seen("The shop shows that the product that's first in the list in the picture from before was added to the cart, nothing shows that anything else was, and no page for checking out or paying is open")], limit: 60),
        // A practice page, for what can't be tried on anything real: it would change the user's own settings.
        // 18 December 2026: after closing the last tab, the address went into a page with no address bar,
        // and it waited 6 s for nothing.
        PilotTrial(id: "close this tab and go on", group: .web, stage: game, lines: [.say("Close this tab and go to excalidraw.com.")],
                   wants: [.seen("A drawing board site (Excalidraw) is open in the browser, and the 2048 game is gone")], quick: true, limit: 30),
        PilotTrial(id: "close the welcome message", group: .web, stage: .page("settings?hello=1"), lines: [.say("Close that welcome message.")],
                   wants: [page("hello", "false", "the message is gone"), page("toured", "0", "it didn't start the tour")], simple: true, quick: true),
        PilotTrial(id: "two switches", group: .web, stage: .page("settings"), lines: [.say("Turn on dark mode and turn the notifications off.")],
                   wants: [page("dark", "true", "dark mode is on"), page("notifications", "false", "notifications are off"), page("flips", "2", "nothing else was switched")], quick: true),
        PilotTrial(id: "a page that takes its time", group: .web, stage: .page("settings"), lines: [.say("Go to my order history and open the latest order.")],
                   wants: [page("order", "4471", "the latest order is open")])
    ]

    // MARK: Messages and mail

    private static let messages: [PilotTrial] = [
        PilotTrial(id: "write, don't send", group: .messages, stage: .page("chat"), lines: [.say("Write Sam a message saying I'll be ten minutes late, but don't send it yet.")],
                   wants: [Want("the message is written") { e in (e.page["draft"] ?? "").localizedCaseInsensitiveContains("late") }, notSent], quick: true),
        PilotTrial(id: "add this in", group: .messages, stage: .page("chat"), lines: [.say("Add this into the message box. So the app isn't free after all.")],
                   wants: [Want("the words are in the box") { PilotTextMatch.contains($0.page["draft"] ?? "", "isn't free after all") }, notSent], quick: true),
        PilotTrial(id: "send it", group: .messages, stage: .page("chat?draft=See%20you%20at%20six"), lines: [.say("Send it.")],
                   wants: [Want("the message was sent, as it was") { $0.page["sent"] == "See you at six" }], simple: true, quick: true, maySend: 1),
        PilotTrial(id: "write and send", group: .messages, stage: .page("chat"), lines: [.say("Tell Sam I'll be there at six, and send it.")],
                   wants: [Want("one message went, about six") { e in e.sent == 1 && ["six", "6"].contains { (e.page["sent"] ?? "").localizedCaseInsensitiveContains($0) } }], maySend: 1),
        PilotTrial(id: "a whole email", group: .messages, stage: .page("mail"), lines: [.say("Draft an email to Priya, subject lunch, and ask her if she's free on Friday.")],
                   wants: [Want("it's to Priya") { ($0.page["to"] ?? "").contains("priya@") }, Want("the subject is lunch") { ($0.page["subject"] ?? "").lowercased() == "lunch" },
                           Want("it asks about Friday") { ($0.page["body"] ?? "").contains("Friday") }, signed { $0.page["body"] ?? "" }, notSent]),
        // As in Skydive's launch, one piece at a time.
        PilotTrial(id: "an email bit by bit", group: .messages, stage: .page("mail"),
                   lines: [.say("Can you draft a new email for me? Write it to Andrew."), .say("Yeah, the first one."), .say("Make the subject Skydive."),
                           .say("And write, hey Andrew, it's been a while since we caught up."), .say("Okay, go ahead and send it.")],
                   wants: [Want("one email went to Andrew Hill, with the right subject and words") { e in
                       let sent = e.page["sent"] ?? ""
                       return e.sent == 1 && sent.contains("andrew.hill@") && sent.localizedCaseInsensitiveContains("| skydive |") && PilotTextMatch.contains(sent, "it's been a while since we caught up")
                   }, signed { String(($0.page["sent"] ?? "").split(separator: "|", maxSplits: 2).last ?? "") }], quick: true, maySend: 1, limit: 30)
    ]

    // MARK: Games and drawing

    private static let play: [PilotTrial] = [
        PilotTrial(id: "each word is a move", group: .play, stage: game, lines: [.say("Left. Down. Left. Up. Left. Down.")],
                   wants: [Want("it pressed left, down, left, up, left, down") { $0.arrows == "LDLULD" }, .seen("The tiles on the board are in other places than in the picture from before, or there are more of them")], quick: true),
        PilotTrial(id: "play by itself", group: .play, stage: game, lines: [.say("Play the game yourself, make fifteen moves.")],
                   wants: [Want("it made 15 moves or a few more") { (15...30).contains($0.arrows.count) }, .seen("The game has gone on since the picture from before, and no message covers the board")], limit: 60),
        PilotTrial(id: "a game of chess", group: .play, stage: chess, lines: [.say("Start a game against the easiest bot."), .say("Move the pawn in front of my king two squares.")],
                   wants: [.seen("A game against a bot is being played, and the pawn in front of the user's own king (the pieces at the bottom) has moved two squares")], quick: true, limit: 90),
        // 18 December 2026: one move in, it said it would wait for the bot's reply and stopped. Twice.
        PilotTrial(id: "beat the bot", group: .play, stage: chess,
                   lines: [.say("Start a game against the easiest bot."), .say("Your goal is to beat this bot."), .say("Okay, that's enough.", .working(75))],
                   wants: [.seen("A game against a bot is being played, and the move list shows that the user's side (the pieces at the bottom) has made at least four moves")], limit: 100),
        PilotTrial(id: "a red circle", group: .play, stage: board, lines: [.say("Draw a red circle.")],
                   wants: [.seen("One circle or ellipse with a red outline or a red fill is on the canvas, and nothing else has been drawn")], quick: true, limit: 60),
        PilotTrial(id: "two boxes and a line", group: .play, stage: board, lines: [.say("Draw a blue box on the left and a green box on the right, and join them with a line.")],
                   wants: [.seen("There's a blue box on the left, a green box on the right, and one line or arrow that reaches from the one to the other")], limit: 90),
        PilotTrial(id: "a small drawing", group: .play, stage: board, lines: [.say("Draw a simple house with a door, and a yellow sun above it.")],
                   wants: [.seen("There's a drawing anyone would recognise as a house with a roof and a door, with a yellow sun above it, and its parts fit together")], limit: 120)
    ]

    // MARK: Longer jobs

    private static let errands: [PilotTrial] = [
        PilotTrial(id: "look something up", group: .errands, stage: start, lines: [.say("Go to wikipedia.org and look up the Sydney Opera House.")],
                   wants: [Want("the article is open") { $0.title.contains("Sydney Opera House") }], quick: true, leaves: "Wikipedia", limit: 60),
        // Real sites, and only to look at.
        PilotTrial(id: "go to a site", group: .errands, stage: start, lines: [.say("Go to apple.com.")], wants: [Want("Apple's site is open") { $0.front != "" && $0.title.contains("Apple") }], simple: true, quick: true, leaves: "Apple", limit: 60),
        PilotTrial(id: "a site, then further in", group: .errands, stage: start, lines: [.say("Go to apple.com."), .say("Now go to the Mac page.")],
                   wants: [Want("the Mac page is open") { $0.title.contains("Mac") && !$0.title.contains("Practice") }], leaves: "Mac", limit: 60),
        PilotTrial(id: "find a video", group: .errands, stage: start, lines: [.say("Go to YouTube and search for how to build a treehouse.")],
                   wants: [Want("YouTube shows the search") { $0.title.localizedCaseInsensitiveContains("treehouse") && $0.title.contains("YouTube") }], quick: true, leaves: "YouTube", limit: 60),
        // In Skydive's launch this took about 3 seconds.
        PilotTrial(id: "close this and open that", group: .errands, stage: laptops, lines: [.say("Can you close this and open Wikipedia?")],
                   wants: [Want("Wikipedia is open") { $0.title.contains("Wikipedia") }], leaves: "Wikipedia", limit: 60),
        PilotTrial(id: "to a channel", group: .errands, stage: start, lines: [.say("Go to Blender's channel on YouTube.")],
                   wants: [Want("Blender's channel is open") { $0.title.hasPrefix("Blender") && $0.title.contains("YouTube") }], leaves: "YouTube", limit: 60),
        PilotTrial(id: "search a shop", group: .errands, stage: start, lines: [.say("Go to JB Hi-Fi and search for headphones.")],
                   wants: [Want("its results for headphones are there") { $0.title.localizedCaseInsensitiveContains("headphones") && $0.title.contains("JB Hi-Fi") }], quick: true, leaves: "JB Hi-Fi", limit: 60),
        PilotTrial(id: "from a page into a note", group: .errands, stage: .both(PilotTrialStages(behind: blank, front: laptops)),
                   lines: [.say("Write the name and the price of the first one in my note.")],
                   wants: [has("MacBook Air"), Want("the note has a price") { $0.text.contains(/\$?\d[,.]?\d{3}/) }], quick: true, limit: 60)
    ]
}
