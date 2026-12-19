import XCTest
@testable import Skyfall

/// What the first evening with Skyfall turned up (18 December 2026): words for Skyfall typed into text,
/// dictation taken as a job, its own message heard as an answer, and labels that covered the window.
final class SkyfallSessionFixesTests: XCTestCase {
    func testSkyfallsNameIsHeard() {
        XCTAssertTrue(PilotHeard.names(in: "Can you hear me, Skyfall?"))
        XCTAssertTrue(PilotHeard.names(in: "hey sky fall open notes"))
        XCTAssertFalse(PilotHeard.names(in: "The pilot said the sky is falling"))
        XCTAssertFalse(PilotHeard.names(in: "Is this app that I'm looking at Claude?"))
        XCTAssertTrue(PilotHeard.names(in: "Skyfall, open my notes"))
        XCTAssertTrue(PilotHeard.names(in: "Hey Skyfall, how are you going?"))
        XCTAssertFalse(PilotHeard.names(in: "Today I tested Skyfall all night"))
        XCTAssertFalse(PilotHeard.names(in: "Rename the Skyfall test folder to Skyfall test old"))
    }

    func testWhatsSaidToSkyfallIsNeverTyped() {
        // "Can you hear me, Skyfall?" in Notes: aside 0.62, typed.
        XCTAssertEqual(PilotJev.use(order: 0.08, does: 0.02, line: 0, corrects: 0.02, aside: 0.62, about: 0.14, hands: 0.67, named: true, words: 5), .request)
        // "Is this app that I'm looking at Claude?" in a chat box, asked of Skyfall.
        XCTAssertEqual(PilotJev.use(order: 0.06, does: 0.02, line: 0.01, corrects: 0.04, aside: 0.34, about: 0.14, hands: 0.43, toMe: 0.85, words: 8), .request)
        // A sentence for the reader stays text.
        XCTAssertEqual(PilotJev.use(order: 0.05, does: 0.02, line: 0, corrects: 0, aside: 0.05, toMe: 0.1, words: 9), .words)
        // A command about the text is still one, name or not.
        XCTAssertEqual(PilotJev.use(order: 0.9, does: 0.05, line: 0.1, corrects: 0.1, aside: 0.05, named: true, words: 4), .edit)
        // Named and saying what to write: Claude does it, not the quick writer.
        XCTAssertEqual(PilotJev.use(order: 0.52, does: 0.2, line: 0, corrects: 0.03, aside: 0.03, about: 0.88, hands: 0.95, toMe: 0.82, named: true, words: 24), .request)
    }

    func testDictationStaysDictation() {
        let field = PilotField(app: "Claude", pid: 1, isInPage: true, isReadable: true)
        // "Go through the logs of this session … provide me a report": for someone else, dictated.
        var heard = PilotHeard(finished: 0.95, use: .request, field: field)
        XCTAssertEqual(heard.whileDictating(words: 40), .words)
        heard.named = true
        XCTAssertEqual(heard.whileDictating(words: 40), .request)
        heard.named = false
        heard.sends = true
        XCTAssertEqual(heard.whileDictating(words: 2), .request, "“send it” still sends")
        XCTAssertEqual(heard.whileDictating(words: 12), .words)
        heard.sends = false
        heard.toMe = 0.95
        XCTAssertEqual(heard.whileDictating(words: 6), .request)
        // Commands about the text are left as they are.
        let edit = PilotHeard(finished: 0.9, use: .edit, field: field)
        XCTAssertEqual(edit.whileDictating(words: 3), .edit)
    }

    func testItsOwnMessageReadOutIsNotAnAnswer() {
        let message = "I couldn't make out \"Collect the quote\" or \"Go back to court\", so I haven't done anything. What would you like me to do?"
        XCTAssertTrue(PilotController.readsOut("I couldn't make out collect the clothes or go back to port, so I haven't done anything.", of: [message]))
        XCTAssertFalse(PilotController.readsOut("Go back to Claude", of: [message]))
        XCTAssertFalse(PilotController.readsOut("Open the newest video on the channel please", of: [message]))
        XCTAssertFalse(PilotController.readsOut("I couldn't make out anything", of: []))
        let made = "I've added a Skyfall test dentist appointment to your calendar for tomorrow at 3 pm."
        XCTAssertFalse(PilotController.readsOut("Delete the Skyfall Test Dentist Appointment.", of: [made]))
        XCTAssertFalse(PilotController.readsOut("Move the Skyfall test dentist appointment to 4 pm tomorrow instead please", of: [made]))
    }

    func testACalloutSitsOutsideTheWindowWithAnArrowToItsThing() throws {
        let display = CGRect(x: 0, y: 0, width: 2240, height: 1260)
        let window = CGRect(x: 600, y: 100, width: 1000, height: 900)
        let button = CGRect(x: 640, y: 180, width: 40, height: 20)
        let text = "Starts a new session"
        let first = PilotMarkLayout.callout(text, for: button, window: window, on: display, avoiding: [])
        XCTAssertLessThanOrEqual(first.card.maxX, window.minX, "on the left, where the button is")
        XCTAssertEqual(first.card.midY, button.midY, accuracy: 1, "level with it")
        XCTAssertTrue(button.insetBy(dx: -12, dy: -12).contains(first.leader.tip))
        // A second one about the next button down doesn't cover the first.
        let next = CGRect(x: 640, y: 195, width: 40, height: 20)
        let second = PilotMarkLayout.callout(text, for: next, window: window, on: display, avoiding: [first.card])
        XCTAssertFalse(second.card.intersects(first.card))
        // Something on the right side goes to the right.
        let right = PilotMarkLayout.callout(text, for: CGRect(x: 1500, y: 300, width: 30, height: 30), window: window, on: display, avoiding: [])
        XCTAssertGreaterThanOrEqual(right.card.minX, window.maxX)
        // A window filling the screen leaves no room outside: the card goes inside, clear of the button, with a short line.
        let inside = PilotMarkLayout.callout(text, for: button, window: display, on: display, avoiding: [])
        XCTAssertTrue(display.contains(inside.card))
        XCTAssertFalse(inside.card.intersects(button))
        XCTAssertTrue(button.insetBy(dx: -12, dy: -12).contains(inside.leader.tip))
        XCTAssertLessThan(inside.leader.length, 200)
    }

    func testCalloutsAreReadAndListed() throws {
        let action = try PilotClaudeAction.read(APIToolCall(id: "1", name: "draw", arguments: #"{"shape": "callout", "what": "the New button", "text": "Starts a session"}"#)).get()
        guard case .run(.mark(let mark), _) = action else { return XCTFail("\(action)") }
        XCTAssertEqual(mark.kind, .callout)
        XCTAssertEqual(mark.ink, .white)
        guard case .failure = PilotClaudeAction.read(APIToolCall(id: "1", name: "draw", arguments: #"{"shape": "callout", "what": "the New button"}"#)) else { return XCTFail("a callout needs words") }
        let listing = PilotMarkLayout.listing([PilotDrawn(number: 3, kind: .callout, about: "“the New button”", text: "Starts a session")])
        XCTAssertTrue(listing.contains("#3 callout “Starts a session” pointing at “the New button”"))
    }

    @MainActor
    func testSkyfallKnowsCalloutsAndGreetings() {
        let draw = PilotClaudeBrain.tools(pauses: false, helped: true).first { $0.name == "draw" }
        XCTAssertTrue(draw?.description.contains("callout") == true)
        XCTAssertNotNil(PilotJev.questions(apps: [])["greets"])
        XCTAssertNotNil(PilotJev.aboutTheText["to_me"])
    }

    func testRepliesAreKeptShort() {
        let short = "Tomorrow you have two events: stand-up at 12:15 pm and a review at 5 pm."
        XCTAssertEqual(PilotReply.brief(short), short)
        let long = "I've labelled three groups of buttons at the top. The workspace switches on the left of the title bar show or hide panels. The buttons on the right are full screen, settings and audio meters. The second row, just below the title, holds the tools for the media pool, the viewer and the timeline. Want me to label the bottom too?"
        let brief = PilotReply.brief(long)
        XCTAssertLessThanOrEqual(brief.split(separator: " ").count, PilotReply.mostWords + 15)
        XCTAssertTrue(brief.hasPrefix("I've labelled three groups"))
        XCTAssertTrue(brief.hasSuffix("Want me to label the bottom too?"), "a question at the end is kept")
    }

    func testOnlyItsOwnWordsInOrderAreAnEcho() {
        let said = PilotEchoFilter.words("DaVinci Resolve isn't in this Mac's app list, so I couldn't open it. Where is it installed? Tell me and I'll open it from there.")
        XCTAssertFalse(PilotEchoFilter.repeats("It is there.", of: said))
        XCTAssertTrue(PilotEchoFilter.repeats("where is it installed", of: said))
        XCTAssertTrue(PilotEchoFilter.repeats("so I couldn't open it where is it installed tell me", of: said))
        XCTAssertFalse(PilotEchoFilter.repeats("I've already installed it in the applications folder", of: said))
    }

    func testAStopAfterOtherWordsStillStops() {
        XCTAssertEqual(PilotUtterance.classify("Just stop for a second. Can you let me know what you're doing?"), .stop(rest: "Can you let me know what you're doing"))
        XCTAssertEqual(PilotUtterance.classify("OK stop"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("Hey Skyfall, wait"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("Just open the notes app please"), .instruction("Just open the notes app please"))
        XCTAssertEqual(PilotUtterance.classify("Don't stop, keep going"), .instruction("Don't stop, keep going"))
    }

    func testAppNotesAreKeptNewestFirstAndOnlyInTheirForm() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(PilotAppNotes.add("Paper: Zoom to Fit needs a click in the page first", in: folder), "Paper")
        XCTAssertEqual(PilotAppNotes.add("Paper: export goes through File > Export, set Where first", in: folder), "Paper")
        XCTAssertEqual(PilotAppNotes.add("paper: zoom to fit needs a click in the page first", in: folder), "paper", "the same line again only moves up")
        XCTAssertNil(PilotAppNotes.add("no app name here", in: folder))
        let notes = PilotAppNotes.notes(for: "Paper", in: folder)
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes[0].lowercased().hasPrefix("zoom to fit"))
        for index in 0..<30 { PilotAppNotes.add("Paper: alpha\(index)x bravo\(index)y charlie\(index)z delta\(index)w", in: folder) }
        XCTAssertEqual(PilotAppNotes.notes(for: "Paper", in: folder).count, PilotAppNotes.mostPerApp)
    }

    /// Seven ways of saying the same thing about Zoom to Fit pushed out how to import every file.
    func testANoteTakesThePlaceOfOnesAboutTheSameThing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        PilotAppNotes.add("Resolve: In the Import Media window, Cmd+A doesn't select every file: drag a box around all the files, then click Open.", in: folder)
        for note in ["Zoom to Fit in the View > Zoom menu is greyed out until you click inside the timeline panel it applies to.",
                     "[Resolve]: Menu item \"View > Zoom > Zoom to Fit\" was greyed out and failed; clicking inside the timeline panel first gives it focus.",
                     "\"Zoom to Fit\" in the View > Zoom menu is greyed out until you click inside the panel it applies to (e.g. the timeline).",
                     "Shift+Z zooms the timeline to fit, but only after you click inside the timeline; View > Zoom > Zoom to Fit is greyed out until then."] {
            PilotAppNotes.add("Resolve: " + note, in: folder)
        }
        let notes = PilotAppNotes.notes(for: "Resolve", in: folder)
        XCTAssertEqual(notes.count, 2, "\(notes)")
        XCTAssertTrue(notes[0].hasPrefix("Shift+Z"), "the newest wording of it stays")
        XCTAssertTrue(notes[1].contains("drag a box"))
    }

    func testTalkToSomeoneElseDuringAJobIsLeftAlone() {
        // The notes Skyfall wrote in Terminal: talk about it, not to it.
        XCTAssertEqual(PilotJev.sense(ends: 0.02, otherJob: 0.3, wrongNow: 0.1, forLater: 0.1, adds: 0.6, asks: 0.8, material: 0.2, talk: 0.96), .nothing)
        // A stop is still a stop, whoever it seems to be for.
        XCTAssertEqual(PilotJev.sense(ends: 0.95, otherJob: 0, wrongNow: 0, forLater: 0, adds: 0, asks: 0, talk: 0.9), .stop(andDo: false))
        XCTAssertNotEqual(PilotJev.sense(ends: 0.02, otherJob: 0.1, wrongNow: 0.1, forLater: 0.1, adds: 0.9, asks: 0.9, talk: 0.07), .nothing)
    }

    func testALongNoteIsKeptWholeInPieces() {
        let long = "File > Import > Media opens a file dialog where cmd+a only selects one item. Drag a box around all files, then click Open. Select clips in the Media Pool, right-click, then Create New Timeline Using Selected Clips. Cmd+t for transitions fails without clip handles."
        let pieces = PilotAppNotes.chunks(of: long)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= PilotAppNotes.longest && !$0.hasSuffix("…") })
        XCTAssertEqual(pieces.joined(separator: " "), long)
    }

    func testWhatTheNoteTakerSaysBecomesNotesForItsApp() {
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "NONE", app: "Paper"), [])
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "- Zoom to Fit needs a click in the page first\nPaper: export is under File > Export", app: "Paper"),
                       ["Paper: Zoom to Fit needs a click in the page first", "Paper: export is under File > Export"])
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "a\nb\nc: one\nd: two\ne: three", app: "Paper").count, 0, "too short to be worth keeping")
        // About another app than the one in front: it goes to the app it names.
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "DaVinci Resolve: the window can't be moved with place_window", app: "Notes", apps: ["DaVinci Resolve", "Notes"]),
                       ["DaVinci Resolve: the window can't be moved with place_window"])
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "Zoom to Fit: needs a click in the timeline", app: "Paper", apps: ["Paper"]),
                       ["Paper: Zoom to Fit: needs a click in the timeline"], "a colon after something that isn't an app")
    }
}

final class SkyfallFrustrationFixesTests: XCTestCase {
    func testAnOpenAppsNameHeardAsAWordLikeIt() {
        let apps = ["Claude", "DaVinci Resolve", "Phi", "Finder", "Notes", "Chess"]
        XCTAssertEqual(PilotSoundAlike.fixed("Stop what you're doing and go to court.", apps: apps)?.text, "Stop what you're doing and go to Claude.")
        XCTAssertEqual(PilotSoundAlike.fixed("Go to Cord.", apps: apps)?.app, "Claude")
        XCTAssertEqual(PilotSoundAlike.fixed("Go back to court", apps: apps)?.app, "Claude")
        XCTAssertNil(PilotSoundAlike.fixed("Go to Claude.", apps: apps), "already right")
        XCTAssertNil(PilotSoundAlike.fixed("Go to chess.com", apps: apps), "a site")
        XCTAssertNil(PilotSoundAlike.fixed("Open notes", apps: apps))
        XCTAssertNil(PilotSoundAlike.fixed("Go to court", apps: ["Finder", "Notes"]), "no open app sounds like it")
        XCTAssertNil(PilotSoundAlike.fixed("Go to the models page", apps: apps))
        XCTAssertNil(PilotSoundAlike.fixed("Go to Gmail", apps: apps + ["Mail"]))
    }

    func testASentenceEndingOnWithIsNotOver() {
        XCTAssertTrue(PilotUtterance.unfinishedEndings.contains("with"))
        XCTAssertTrue(PilotUtterance.unfinishedEndings.contains("about"))
    }
}

/// A timed job stopped and nudged on (19 December 2026): a wait for a moment told together with what
/// was to be done then, a request quoted back whole, and "go" after a stop.
@MainActor
final class SkyfallWaitAndNudgeTests: XCTestCase {
    func testWhatARequestIsForIsItsFirstLineOrFirstSentences() {
        let long = "Answer each question on this page in turn, until the end screen shows.\n\nNever ask me anything. Everything here is allowed."
        XCTAssertEqual(PilotPace.aim(of: long), "Answer each question on this page in turn, until the end screen shows.")
        XCTAssertEqual(PilotPace.aim(of: "  beat this bot  "), "beat this bot")
        let oneLine = String(repeating: "Keep playing until someone wins the game. ", count: 10)
        let aim = PilotPace.aim(of: oneLine)
        XCTAssertLessThanOrEqual(aim.count, PilotPace.longestAim)
        XCTAssertTrue(aim.hasPrefix("Keep playing until someone wins the game."))
        var pace = PilotPace()
        pace.heard(walk: 0, untilStop: 0, timed: 0, toEnd: 0.95, said: long)
        XCTAssertEqual(pace.goal, "Answer each question on this page in turn, until the end screen shows.")
    }

    func testWordsThatCameUpWhileWaitingAreNewsAndAClockGoingOnIsNot() {
        let before = ["Waiting room · Team call", "Elapsed 00:25.26", "-04:19.74", "Lobby"]
        XCTAssertEqual(PilotPace.news(["Waiting room · Team call", "Elapsed 00:31.02", "-04:13.98", "Lobby"], since: before).words, 0, "only figures moved")
        XCTAssertEqual(PilotPace.news(["Waiting rnom · Team call", "Elapsed 00:31.02", "Lobby"], since: before).words, 1, "a word misread")
        XCTAssertEqual(PilotPace.news(["Waiting room", "Team call", "Lobby"], since: before).words, 0, "a line read in two pieces")
        let found = PilotPace.news(["Waiting room · Team call", "Lobby", "The host has let you in now"], since: before)
        XCTAssertGreaterThanOrEqual(found.words, PilotPace.newsWords)
        XCTAssertEqual(found.lines, ["The host has let you in now"])
    }

    func testTheWatchKeepsOnlyRealNewsAndTheScreenItCameFrom() {
        let watch = PilotNewsWatch()
        watch.read(["Waiting room · Team call", "Elapsed 00:25.26"], sequence: 1)
        watch.read(["Waiting room · Team call", "Elapsed 00:26.40", "Connecting"], sequence: 2)
        XCTAssertNil(watch.news, "a figure and one word")
        watch.read(["Waiting room · Team call", "The host has let you in now"], sequence: 3)
        XCTAssertEqual(watch.news?.text, "The host has let you in now")
        XCTAssertEqual(watch.news?.sequence, 3)
    }

    /// Once Claude gives up on a part, Skyfall waits for a new page, not a new line on the same one.
    func testTheNextPartIsANewPageNotALine() {
        let watch = PilotNewsWatch(enough: PilotPace.nextPartWords)
        watch.read(["Orders · Awaiting shipment", "1:56:04 AM", "Viewing 1–4 of 4"], sequence: 1)
        watch.read(["Orders · Awaiting shipment", "1:57:30 AM", "Viewing 1–4 of 4", "Saved just now"], sequence: 2)
        XCTAssertNil(watch.news, "a clock and a short line")
        watch.read(["Question 3 of 15", "Plan the camping trip for the group", "The clock starts when the page appears. Read it before you start."], sequence: 3)
        XCTAssertEqual(watch.news?.sequence, 3)
    }

    /// A box only a person may tick ended a timed run: it's handed to them, and the job waits for it.
    func testAHandOverIsReadAndOnlyOfferedWithChecking() {
        let call = APIToolCall(id: "1", name: "hand_over", arguments: #"{"ask": "Tick “I'm not a robot”.", "shows": "the box is ticked"}"#)
        XCTAssertEqual(try? PilotClaudeAction.read(call).get(), .handOver("Tick “I'm not a robot”.", shows: "the box is ticked"))
        XCTAssertNil(try? PilotClaudeAction.read(APIToolCall(id: "2", name: "hand_over", arguments: #"{"ask": "Tick it."}"#)).get(), "nothing to wait for")
        XCTAssertTrue(PilotClaudeBrain.tools(pauses: false, helped: true).contains { $0.name == "hand_over" })
        XCTAssertFalse(PilotClaudeBrain.tools(pauses: false, helped: false).contains { $0.name == "hand_over" }, "it waits on Jev's checking")
    }

    func testANoteThatSaysThereIsNothingToKeepIsNoNote() {
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "[Paper]: the steps show the page was read; no lasting lesson, so nothing is worth keeping.", app: "Paper"), [])
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "Paper: NONE", app: "Paper"), [])
        XCTAssertEqual(PilotAppNotes.lines(fromTaker: "[Paper]: export is under File > Export", app: "Paper"), ["Paper: export is under File > Export"])
    }

    func testANudgeIsNoRepeatOfALongRequest() {
        XCTAssertFalse(PilotSessionRecorder.soundsLike("go", "Keep answering the questions and never stop to wait for me: go on"))
        XCTAssertTrue(PilotSessionRecorder.soundsLike("open the weather site", "open the weather site please"))
    }

    /// Two of fifteen parts in, Haiku gave up on one it wouldn't do and the whole job ended with it.
    func testAJobWithAGoalIsntGivenUpOverOnePart() {
        var pace = PilotPace()
        pace.heard(walk: 0, untilStop: 0, timed: 0, toEnd: 0.95, said: "Answer each question on this page in turn")
        pace.refuse()
        pace.refuse()
        XCTAssertFalse(pace.mayRefuse)
        XCTAssertTrue(pace.mayPushOn, "it may leave the part, not the job")
        for _ in 2..<PilotPace.mostPushesOn { pace.refuse() }
        XCTAssertFalse(pace.mayPushOn, "but not for ever with nothing done")
        pace.did(.wait(milliseconds: 1000), turn: nil)
        XCTAssertTrue(pace.mayRefuse)
        var tour = PilotPace()
        tour.heard(walk: 0.9, untilStop: 0, timed: 0)
        tour.refuse()
        tour.refuse()
        XCTAssertFalse(tour.mayPushOn, "only a job with a goal")

        let goal = "Answer each question on this page in turn"
        XCTAssertNotNil(PilotGoalCheck(reached: 0.07, offers: 0.04, unfinished: 0.93).givesUp(goal))
        XCTAssertNil(PilotGoalCheck(reached: 0.6, offers: 0.04, unfinished: 0.93).givesUp(goal), "it may be there")
        XCTAssertNil(PilotGoalCheck(reached: 0.07, offers: 0.04, unfinished: 0.1).givesUp(goal), "it says it's done")
    }

    /// "If it looks stuck, wait a few seconds" isn't a time to wait after every click.
    func testOnlyAClearYesGivesTheJobATime() {
        var pace = PilotPace()
        pace.heard(walk: 0, untilStop: 0, timed: 0.54, toEnd: 0.98, said: "Do the questions. If it looks stuck, wait a few seconds")
        XCTAssertEqual(pace.timeGiven, false)
        XCTAssertEqual(pace.replacing(.hold(seconds: 3, afterStill: true)), .wait(milliseconds: 2000))
    }

    func testClaudeIsToldWhereItsPictureComesFromAndThatTypedTextOnScreenIsStillTheirs() {
        XCTAssertTrue(PilotClaudeBrain.stillStands("beat this bot").contains("“beat this bot”"))
        XCTAssertFalse(PilotClaudeBrain.typed.contains("on the screen"), "said only where it matters")
    }
}
