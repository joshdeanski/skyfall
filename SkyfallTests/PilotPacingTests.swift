import XCTest
@testable import Skyfall

/// Taking the user through something at a pace they can read, to the end, and going on until they
/// say stop (18 December 2026: a tour on Haiku waited 15 s on a screen that wanted a click, flipped
/// cards every 2 s, and stopped half way).
final class PilotPacingTests: XCTestCase {
    func testReadingTimeComesFromTheWords() {
        XCTAssertEqual(PilotPace.readingTime(words: 0), PilotPace.shortestRead)
        XCTAssertEqual(PilotPace.readingTime(words: 27), 4.5, accuracy: 0.01)
        XCTAssertEqual(PilotPace.readingTime(words: 400), PilotPace.longestRead)
        // An intro of about 35 words: well under the 15 s that was guessed.
        XCTAssertLessThan(PilotPace.readingTime(words: 35), 7)
    }

    func testOnlyRealWordsAreCounted() {
        XCTAssertEqual(PilotPace.words(in: "Alex has entered the universe"), 5)
        XCTAssertEqual(PilotPace.words(in: "You ran 10B tokens this year."), 6)
        // Letters on a picture, read as text, aren't something to read.
        XCTAssertEqual(PilotPace.words(in: "J V U L"), 0)
        XCTAssertEqual(PilotPace.words(in: "#1 Text"), 1)
        XCTAssertEqual(PilotPace.plain("  Next   →  "), "next →")
        XCTAssertEqual(PilotPace.newWords(in: ["alex has entered the universe", "next", "l r j", "you ran 10b tokens this year."]), 11)
    }

    func testWhatJevHeardLastsTheJob() {
        var pace = PilotPace()
        pace.heard(walk: 0.9, untilStop: 0.1, timed: 0.1)
        XCTAssertTrue(pace.walksThrough)
        XCTAssertFalse(pace.untilStopped)
        XCTAssertEqual(pace.timeGiven, false)
        // "your waiting too long" says nothing of the kind, and changes nothing.
        pace.heard(walk: 0.1, untilStop: 0.1, timed: 0.2)
        XCTAssertTrue(pace.walksThrough)
        XCTAssertTrue(pace.keepsGoing)
        pace.heard(walk: 0.1, untilStop: 0.8, timed: 0.9)
        XCTAssertTrue(pace.untilStopped)
        XCTAssertEqual(pace.timeGiven, true)
        // Unsure isn't yes.
        var unsure = PilotPace()
        unsure.heard(walk: 0.6, untilStop: 0.6, timed: 0.4)
        XCTAssertFalse(unsure.keepsGoing)
    }

    /// "Your goal is to beat this bot": Haiku played one move, said it would wait for the reply and called
    /// `done` (18 December 2026). A goal lasts the job, and a finish is questioned until it's reached.
    func testAGoalLastsTheJobAndAFinishIsQuestioned() {
        var pace = PilotPace()
        pace.heard(walk: 0.0, untilStop: 0.04, timed: 0.01, toEnd: 0.98, said: "Uh your goal is to beat this bot")
        XCTAssertEqual(pace.goal, "Uh your goal is to beat this bot")
        XCTAssertTrue(pace.keepsGoing)
        pace.heard(walk: 0, untilStop: 0, timed: 0, toEnd: 0.99, said: "obviously you keep going")
        XCTAssertEqual(pace.goal, "Uh your goal is to beat this bot", "the first one stays")
        // Many moves, each a chance to stop early: more refusals than a tour gets.
        for move in 0..<PilotPace.mostRefusalsOnTheWay {
            XCTAssertTrue(pace.mayRefuse, "move \(move)")
            pace.refuse()
            pace.did(.wait(milliseconds: 1000), turn: nil)
        }
        XCTAssertFalse(pace.mayRefuse, "but not for ever")
        // Twice in a row with nothing done in between, a finish stands.
        var insists = PilotPace()
        insists.heard(walk: 0, untilStop: 0, timed: 0, toEnd: 0.9, said: "win")
        insists.refuse()
        insists.refuse()
        XCTAssertFalse(insists.mayRefuse)
        var unsure = PilotPace()
        unsure.heard(walk: 0, untilStop: 0, timed: 0, toEnd: 0.6, said: "maybe")
        XCTAssertNil(unsure.goal)
        XCTAssertFalse(unsure.keepsGoing)
    }

    /// Jev's answers on 18 December 2026, from the session's own screens and Haiku's words.
    func testAGoalIsOnlyOverOnceTheScreenShowsIt() {
        let goal = "Uh your goal is to beat this bot"
        XCTAssertNotNil(PilotGoalCheck(reached: 0.05, offers: 0.76, unfinished: 0.98).notOver(goal), "after 1. e4: “I'll wait for his move”")
        XCTAssertNotNil(PilotGoalCheck(reached: 0.05, offers: 0.04, unfinished: 0.06).notOver(goal), "after 2. Nf3: “I'll stop there”")
        XCTAssertTrue(PilotGoalCheck(reached: 0.05).notOver(goal)?.contains(goal) == true)
        XCTAssertNil(PilotGoalCheck(reached: 0.9, unfinished: 0.9).notOver(goal), "reached is reached")
        XCTAssertNil(PilotGoalCheck(reached: 0.58, offers: 0.2, unfinished: 0.37).notOver(goal), "unsure, and nothing says it isn't: it stands")
        XCTAssertNotNil(PilotGoalCheck(reached: 0.5, unfinished: 0.8).notOver(goal))
    }

    func testAWaitOfTheModelsOwnLengthIsNoFixedWait() {
        let guessed = PilotCommand.hold(seconds: 15, afterStill: true)
        var pace = PilotPace()
        // Nobody could tell whether a time was given: it stays.
        XCTAssertEqual(pace.replacing(guessed), guessed)
        pace.heard(walk: 0, untilStop: 0, timed: 0)
        XCTAssertEqual(pace.replacing(guessed), .wait(milliseconds: 2000))
        XCTAssertEqual(pace.replacing(.hold(seconds: 3, afterStill: false)), .wait(milliseconds: 2000))
        XCTAssertEqual(pace.replacing(.hold(seconds: 1, afterStill: false)), .wait(milliseconds: 1000))
        pace.walksThrough = true
        XCTAssertEqual(pace.replacing(guessed), .watch)
        // A time the user gave is kept to.
        pace.heard(walk: 0, untilStop: 0.9, timed: 0.9)
        XCTAssertEqual(pace.replacing(guessed), guessed)
        XCTAssertEqual(pace.replacing(.wait(milliseconds: 4000)), .wait(milliseconds: 4000))
    }

    func testPageTurnsWaitUntilTheLastPageHasBeenRead() {
        let start = PilotCommand.click(.point(CGPoint(x: 1, y: 1)), button: .left, count: 1)
        func click(_ x: CGFloat, _ y: CGFloat) -> PilotPace.Turn? { PilotPace.turn(start, at: CGPoint(x: x, y: y)) }
        var pace = PilotPace()
        pace.walksThrough = true
        // Getting there: a menu, then a link. Nothing to read along the way.
        pace.did(start, turn: click(980, 60))
        XCTAssertFalse(pace.readsFirst(click(668, 89)))
        pace.did(start, turn: click(668, 89))
        XCTAssertFalse(pace.readsFirst(click(228, 535)))
        pace.did(start, turn: click(228, 535))
        // The same button again is a page turn: the page it brought up is read first.
        XCTAssertTrue(pace.readsFirst(click(232, 531)))
        pace.did(.watch, turn: nil)
        XCTAssertFalse(pace.readsFirst(click(232, 531)))
        pace.did(start, turn: click(232, 531))
        XCTAssertTrue(pace.inside)
        // Once the parts have begun, any turn waits for the reading: two clicks in one reply too.
        XCTAssertTrue(pace.readsFirst(click(900, 400)))
        XCTAssertTrue(pace.readsFirst(PilotPace.turn(.key("Right"), at: nil)))
        XCTAssertFalse(pace.readsFirst(PilotPace.turn(.type("hi", into: nil), at: nil)))
        // Other jobs keep their speed.
        var other = PilotPace()
        other.did(start, turn: click(228, 535))
        other.did(start, turn: click(228, 535))
        XCTAssertFalse(other.readsFirst(click(228, 535)))
    }

    func testAFinishIsTurnedDownOnlySoOften() {
        var pace = PilotPace()
        XCTAssertFalse(pace.mayRefuse)
        pace.untilStopped = true
        pace.refuse()
        pace.refuse()
        // Twice in a row with nothing done in between: then it stands.
        XCTAssertFalse(pace.mayRefuse)
        // Waiting for something counts as doing something.
        pace.did(.watch, turn: nil)
        XCTAssertTrue(pace.mayRefuse)
        for _ in 0..<10 {
            pace.refuse()
            pace.did(.key("Right"), turn: PilotPace.turn(.key("Right"), at: nil))
        }
        // However it goes, a job can't be held up for ever.
        XCTAssertFalse(pace.mayRefuse)
    }

    func testWhatJevSeesDecidesWhetherItsOver() {
        XCTAssertNil(PilotAhead().notOver)
        // The intro was still playing, and Claude said the tour hadn't started (18 December 2026).
        XCTAssertNotNil(PilotAhead(wayOn: 0.4, playing: 0.8, offers: 0.18, unfinished: 0).notOver)
        XCTAssertNotNil(PilotAhead(wayOn: 0.4, playing: 0, offers: 0.18, unfinished: 0.9).notOver)
        XCTAssertNotNil(PilotAhead(wayOn: 0.65).notOver)
        XCTAssertNotNil(PilotAhead(offers: 0.8).notOver)
        XCTAssertNil(PilotAhead(wayOn: 0.4, playing: 0.3, offers: 0.18, unfinished: 0.2).notOver)
    }

    func testTurnsAreTheSameButtonGiveOrTakeWhereOnIt() {
        XCTAssertTrue(PilotPace.Turn.click(CGPoint(x: 228, y: 535)).matches(.click(CGPoint(x: 240, y: 545))))
        XCTAssertFalse(PilotPace.Turn.click(CGPoint(x: 228, y: 535)).matches(.click(CGPoint(x: 340, y: 535))))
        XCTAssertTrue(PilotPace.Turn.key("Right").matches(.key("right")))
        XCTAssertFalse(PilotPace.Turn.key("Right").matches(.scroll("down")))
    }

    @MainActor
    func testClaudeIsToldNotToSkipAnything() {
        XCTAssertTrue(PilotClaudeBrain.walkThrough.contains("skip nothing"))
        XCTAssertTrue(PilotClaudeBrain.walkThrough.contains("let_them_read"))
        XCTAssertLessThanOrEqual(PilotClaudeBrain.longestExpectOnATour, 10)
    }

    @MainActor
    func testJevIsAskedWhatKindOfJobItIs() {
        let questions = PilotJev.questions(apps: [])
        for key in ["walk", "until_stop", "timed", "carry_on"] { XCTAssertNotNil(questions[key], key) }
        for question in [PilotJev.wayOn, PilotJev.offersToCarryOn, PilotJev.saysUnfinished, PilotJev.playing] {
            XCTAssertNotNil(question["instructions"])
        }
    }
}
