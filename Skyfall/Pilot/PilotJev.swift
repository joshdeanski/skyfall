import CoreGraphics
import Foundation

// MARK: - Talking to Jev

/// TypeSafe's decision model. It can't write or plan; it answers multiple-choice, yes/no and
/// "where is it" questions about a picture in about a third of a second, all in one request.
struct PilotJevClient: Sendable {
    struct Answer: Sendable {
        var choice = ""
        /// How sure it is of a choice or a box.
        var confidence = 0.0
        /// The answer to a yes/no question: 0 is no, 1 is yes.
        var yes = 0.0
        /// Where something is, as fractions of the picture.
        var box: CGRect?
    }

    struct Failure: LocalizedError { var errorDescription: String? }

    /// Pinned, because pictures and boxes are still changing between versions.
    static let model = "jev-1.16.0"
    static let endpoint = URL(string: "https://api.typesafe.ai/v1/systemone")!
    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // It normally takes a third of a second. If it stalls, don't keep the user waiting for it.
        configuration.timeoutIntervalForRequest = 1.5
        return URLSession(configuration: configuration)
    }()

    var apiKey: String
    var session: URLSession = sharedSession
    /// Told what each request used. Only input is billed, pictures included.
    var onUsage: (@MainActor @Sendable (TokenUsage) -> Void)?

    /// Opens the connection ahead of time (no key, nothing sent, nothing billed).
    static func warmUp() {
        var request = URLRequest(url: endpoint, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        Task { _ = try? await sharedSession.data(for: request) }
    }

    /// `pictures` are named as the questions name them.
    @MainActor
    func ask(_ state: [String: Any], pictures: [String: Data], _ questions: [String: Any]) async throws -> [String: Answer] {
        let references = pictures.mapValues { _ in UUID().uuidString }
        var assets: [String: Any] = [:]
        for (name, reference) in references {
            assets[reference] = ["type": "image", "format": "jpg", "data_base64": pictures[name]!.base64EncodedString()]
        }
        var body: [String: Any] = [
            "model": Self.model,
            "state": state.merging(references) { $1 },
            "questions": questions
        ]
        // An empty list is refused.
        if !assets.isEmpty { body["assets"] = assets }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Pictures and boxes are a preview that has to be asked for.
        request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw Failure(errorDescription: status == 401 ? "TypeSafe didn't accept the key" : "TypeSafe answered with error \(status)")
        }
        if let usage = Self.usage(data) { onUsage?(usage) }
        return try Self.read(data)
    }

    static func usage(_ data: Data) -> TokenUsage? {
        guard let usage = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["usage"] as? [String: Any],
              let input = (usage["input_tokens"] as? NSNumber)?.intValue else { return nil }
        return TokenUsage(inputTokens: input, outputTokens: (usage["output_tokens"] as? NSNumber)?.intValue ?? 0)
    }

    static func read(_ data: Data) throws -> [String: Answer] {
        guard let answers = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["answers"] as? [String: [String: Any]] else {
            throw Failure(errorDescription: "TypeSafe's answer couldn't be read")
        }
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        return answers.mapValues { raw in
            var answer = Answer(choice: raw["choice"] as? String ?? "", confidence: number(raw["confidence"]) ?? 0, yes: number(raw["noul"]) ?? 0)
            if let box = raw["box"] as? [String: Any], let left = number(box["left"]), let right = number(box["right"]),
               let top = number(box["top"]), let bottom = number(box["bottom"]), right > left, bottom > top {
                answer.box = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            }
            return answer
        }
    }
}

// MARK: - Pilot's reflexes

/// A click, and the window as it was just before, to tell afterwards whether it did anything.
struct PilotClick: Equatable {
    /// On the display, in points.
    var point: CGPoint
    var window: PilotFrame

    static func == (a: PilotClick, b: PilotClick) -> Bool { a.point == b.point && a.window.sequence == b.window.sequence }
}

/// Uses Jev for what doesn't need thinking: deciding whether a request is one simple action, and
/// finding the thing to click. Anything else, or anything it isn't sure of, is Claude's.
///
/// It also checks that clicks registered and that the screen shows what Claude expects before
/// anything is built on it, and sorts what the user says while Pilot is working.
///
/// The same rule as the Claude engine: nothing in here may name an app, a site or a kind of task.
@MainActor
final class PilotJev {
    enum Decision: Equatable {
        case click(PilotClick, risky: Bool)
        case scroll(PilotScrollDirection, lines: Int, at: CGPoint)
        /// An app's name or a web address.
        case open(String)
        case window(PilotWindowMove, little: Bool)
        /// Showing where something is, on the display.
        case point(CGRect)
        /// A stray word, or talking to someone else.
        case nothing
        /// Claude should do it.
        case think
    }

    /// Below this, a request isn't simple enough to act on without Claude.
    static let sureOfKind = 0.7
    /// Below this, what was asked for probably isn't on screen.
    static let sureItIsThere = 0.6
    /// Below this, a spot gets a second, closer look.
    static let sureOfSpot = 0.9
    nonisolated static let pictureSize: CGFloat = 1280
    /// Below this, a click probably did nothing. On 94 saved before-and-after pairs, clicks that
    /// worked scored 0.48 and up (but for putting the caret in a field) and misses 0.26 at most.
    /// How sure the click check has to be that nothing happened, to call a click missed.
    static let sureItMissed = 0.5
    /// Opening a site is harmless and easily undone, so it takes less.
    static let sureOfSite = 0.5
    /// How long a click gets to show that it did something.
    static let patienceWithAClick: Duration = .milliseconds(1300)
    /// From here on, a yes/no question is answered yes; up to `no`, it's answered no. Anything in
    /// between isn't settled, and every use of them says what happens then.
    nonisolated static let yes = 0.7, no = 0.3
    /// From here on, the screen shows what Claude expected. Being wrong costs one more look.
    static let sureItIsSo = 0.5

    private var client: PilotJevClient
    private let desk: PilotDesk

    init(client: PilotJevClient, desk: PilotDesk) {
        self.client = client
        self.desk = desk
        self.client.onUsage = { [weak desk] usage in desk?.recordUsage(usage, model: PilotJevClient.model) }
    }

    // MARK: Questions

    static let kind: [String: Any] = [
        "type": "choice",
        "instructions": "`user_said` is what someone just said aloud to the assistant that works their Mac, with `screen` in front of them. What does it take to do exactly that, and all of it?",
        "criteria": [
            "click": "One single click on something that can be seen in `screen` now does all of it.",
            "scroll_down": "Only scrolling down or further along, by a bit or a page.",
            "scroll_up": "Only scrolling back up, by a bit or a page.",
            "window": "Only moving or sizing the window in front, by itself: to one side, half or corner of the display, the middle, as large as it goes, or a bit wider, narrower, taller, shorter, bigger or smaller.",
            "open_app": "Only opening or switching to one of the apps in `installed_apps`. The name may be misheard.",
            "point_out": "Only showing the user where one thing in `screen` is, by pointing at, circling or highlighting it, without doing anything to it.",
            "more": "Anything else: several steps, typing, searching, a website, a key press, drawing, labelling or explaining things, a question to answer, something not in `screen`, or words that are cut off or unclear.",
            "nothing": "No request at all: a stray word, a bare yes or no, thanks, thinking aloud, or talking to someone else."
        ]
    ]

    /// With `kind`. On 22 ways of asking for it and 20 other things about sizes, places and windows, none
    /// of the others was taken for it (18 December 2026, jev-1.16.0).
    static let windowMove: [String: Any] = [
        "type": "choice",
        "instructions": "How does `user_said` want the window in front to be moved or sized?",
        "criteria": [
            "left_half": "It fills the left half of the display.", "right_half": "It fills the right half of the display.", "top_half": "It fills the top half.", "bottom_half": "It fills the bottom half.",
            "fill": "It fills the whole display, or is as large as it goes.", "centre": "It stays the same size and goes to the middle.",
            "wider": "It gets wider.", "narrower": "It gets narrower, less wide.", "taller": "It gets taller.", "shorter": "It gets shorter, less high.", "bigger": "It gets bigger all round.", "smaller": "It gets smaller all round.",
            "other": "Something else: another place, an exact size, or it isn't said which."
        ]
    ]

    /// Added only when the words hold a web address.
    static let site = "Only opening the website whose address is in `user_said`, at its front page, in a new tab or not, and nothing else on it or after it."

    static let landed: [String: Any] = [
        "type": "choice",
        "instructions": "`before` is the front window of a Mac with a red ring around the spot that was then clicked. `after` is the front window a moment later. Which fits `after`?",
        "criteria": [
            "worked": "The click did its job: what it opens, closes, selects or shows has happened, or is loading.",
            "waiting": "What was in the red ring is still there waiting to be clicked, as if nobody had clicked it. Adverts, pictures and videos that change by themselves don't count."
        ]
    ]

    // What's said while Pilot works. Each question is one judgment; `sense` decides what to do.
    static let aboutNewWords: [String: Any] = [
        "ends": ["type": "noul", "instructions": "`user_said` was said aloud to an assistant that is busy with `current_task`. Does it tell the assistant to stop, quit or give up `current_task`?",
                 "criteria": ["true": "The user no longer wants `current_task` to go on, for example they want it closed, dropped or left.",
                              "false": "The user still wants `current_task`, for example they add to it, correct it, cheer it on or say not to stop."]],
        "other_job": ["type": "noul", "instructions": "Does `user_said` ask the assistant to go and do something that has nothing to do with `current_task`?"],
        "wrong_now": ["type": "noul", "instructions": "Does `user_said` say that what the assistant is doing right now should be done differently?",
                      "criteria": ["true": "It corrects or redirects the work, such as another place, size, choice or way of doing it.",
                                   "false": "It is happy with the work, adds something more to it, or is about something else."]],
        "for_later": ["type": "noul", "instructions": "Does `user_said` ask for something to be done later on in `current_task`, or once it's finished?",
                      "criteria": ["true": "The assistant should first go on with what it is doing, for example until the next step, turn or the end.",
                                   "false": "The assistant should do it now, or should not go on with `current_task` at all."]],
        "material": ["type": "noul", "instructions": "Does `user_said` give words, facts or ideas that belong in what `current_task` is making?",
                     "criteria": ["true": "It is something to write down, include or use in it, even if nothing is asked for.",
                                  "false": "It is an instruction, encouragement, a stray word, or talk about something else."]],
        "adds": ["type": "noul", "instructions": "Does `user_said` ask for something extra on top of `current_task`, leaving what is already being done as it is?"],
        // Talk about Skyfall to someone else, picked up while it worked, became a task: it opened Terminal to
        // write notes (19 December 2026). On jev-1.16.0 that was 0.96; asking, correcting, stopping and
        // cheering on 0.07 and under.
        "talk": ["type": "noul", "instructions": "`user_said` was picked up by the microphone while the assistant works on `current_task`. Was it said to someone or something else, such as a person in the room, another app or assistant, or the user thinking aloud, rather than to this assistant about `current_task`?",
                 "criteria": ["true": "It is talk that isn't meant for this assistant: it describes, explains or discusses things, or speaks about the assistant from outside, without asking it to do anything for `current_task`.",
                              "false": "It speaks to this assistant: it asks for something, corrects it, answers it, stops it or cheers it on."]],
        "asks": ["type": "noul", "instructions": "Does `user_said` ask for something to be done, other than only to stop or only to keep going?",
                 "criteria": ["true": "There is something to do, such as open, close, add, change or find something.",
                              "false": "It is only a stop, encouragement to keep going, a comment, praise, a stray word or talk with someone else."]]
    ]

    /// What new words mean for the work in hand. When the answers don't settle it, the middle road.
    nonisolated static func sense(ends: Double, otherJob: Double, wrongNow: Double, forLater: Double, adds: Double, asks: Double, material: Double = 0, talk: Double = 0) -> PilotSense {
        // Said to someone else: nothing for the job, unless it plainly stops it.
        if talk >= sureItIsTalk, ends < yes { return .nothing }
        // "Close this after this move" ends it too, but not yet.
        // "Don't do that yet" is for later too, but what's being done now is wrong.
        if forLater >= yes { return wrongNow >= yes ? .rethink : .carryOn }
        if ends >= yes { return .stop(andDo: asks >= 0.5) }
        if otherJob >= yes, ends > no, wrongNow <= no { return .stop(andDo: true) }
        if wrongNow > no || ends > no { return .rethink }
        // "It also gets really hot" asks for nothing, but it belongs in the note being written.
        if asks <= no { return material >= yes ? .carryOn : .nothing }
        if adds >= yes || otherJob >= yes { return .carryOn }
        return .rethink
    }

    static let shown: [String: Any] = [
        "type": "noul",
        "instructions": "`screen` is the front window of a Mac as it looks right now. Is what `expected` describes true of it?",
        "criteria": ["true": "It can be seen in `screen` that this is so.", "false": "`screen` shows something else, or still looks as it would before this happened."]
    ]

    /// Haiku wrote `finished_if` about a point on the way, "a compose window with To, Subject and body
    /// filled in", and the job ended there with the email never sent (19 December 2026). Of 12 tries on
    /// jev-1.16.0, every point on the way was under 0.1 and every end above 0.75.
    static let allOfIt: [String: Any] = [
        "type": "noul",
        "instructions": "Someone asked an assistant on their Mac for `request`. Once the screen shows what `expected` describes, has everything they asked for been done?",
        "criteria": ["true": "`expected` is how things look after every part of `request` has been carried out.",
                     "false": "`expected` is a point on the way, and a part of `request` is still to be done after it."]
    ]

    /// Haiku called `done` at YouTube's search results when asked to play a video, and with a Save
    /// dialog still open when asked to save (19 December 2026). On 9 ends from that night, the two
    /// unfinished were 0.06; finished ones 0.16 to 0.96.
    static let allDone: [String: Any] = [
        "type": "noul",
        "instructions": "Someone asked an assistant on their Mac for `request`. `screen` shows the Mac now, and `reply` is what the assistant is about to tell them. Has everything they asked for been done?",
        "criteria": ["true": "`screen` shows the result of every part of `request`, or `reply` gives them what they asked to be told.",
                     "false": "A part of `request` hasn't happened yet: something they asked for isn't shown on `screen`."]
    ]

    /// How sure it is that the whole request is done, going by every window on screen and the reply.
    func allDone(_ request: String, reply: String) async throws -> Double {
        let view = try await desk.workspace()
        guard let picture = await Self.encode(view) else { return 1 }
        return try await client.ask(["request": request, "reply": reply.isEmpty ? "(nothing)" : reply], pictures: ["screen": picture.jpeg], ["done": Self.allDone])["done"]?.yes ?? 1
    }

    /// Haiku wrote a whole email it was asked to send, then said "I haven't sent it" and stopped (19
    /// December 2026). On jev-1.16.0, replies owning up to a part not done were 0.98 and up; done ones 0.1
    /// and under.
    static let leftUndone: [String: Any] = [
        "type": "noul",
        "instructions": "`request` is what someone asked an assistant on their Mac to do, and `reply` is what it's about to tell them. Does `reply` say that part of what they asked for hasn't been done?",
        "criteria": ["true": "It says it didn't do, didn't finish or held back some of what `request` asks for.",
                     "false": "It says it did what was asked, or it answers what they asked."]
    ]

    /// A reply that needs the user's choice, details or order to go on isn't to be turned down: "I need your
    /// scene order and cuts" was, and Claude went off to do something else (19 December 2026). On
    /// jev-1.16.0, 1.0 for those and 0.01 and under for the rest.
    static let needsThem: [String: Any] = [
        "type": "noul",
        "instructions": "`reply` is what an assistant on a Mac is about to tell the user who asked for `request`. Does it ask the user for something only they can give, such as a choice, details or an order, before the rest can be done?",
        "criteria": ["true": "It says what it needs from the user to go on, such as which one, what order, or what to write.",
                     "false": "It needs nothing from them: it reports, or says it didn't do something without needing their input."]
    ]

    /// How sure it is that the reply owns up to part of the request not being done, and that it waits on
    /// the user for the rest. Words only: quick.
    func leavesUndone(_ request: String, reply: String) async throws -> (undone: Double, needsThem: Double) {
        let answers = try await client.ask(["request": request, "reply": reply], pictures: [:], ["undone": Self.leftUndone, "needs_them": Self.needsThem])
        return (answers["undone"]?.yes ?? 0, answers["needs_them"]?.yes ?? 0)
    }

    /// "Type this in for me" was asked about ("What text should I type?") and what came next was taken as
    /// answers, not typed (19 December 2026). On jev-1.16.0, six such requests were 0.84 and up, and
    /// requests that hold their own words or ask for something else 0.01 and under.
    static let writesNext: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` ask the assistant to type what they are about to say next, without the words to type being in it yet?",
        "criteria": ["true": "They ask for something to be typed or written down, and the words themselves are still to come: “this” or “what I say” with nothing after it.",
                     "false": "It already holds the words to type, or it asks for something else."]
    ]

    /// How sure it is that the user's next words are to be typed. Words only: quick.
    func writesNext(_ said: String) async throws -> Double {
        try await client.ask(["user_said": said], pictures: [:], ["writes_next": Self.writesNext])["writes_next"]?.yes ?? 0
    }

    /// Whether what Claude said to look for is the end of the whole request, not a step on the way.
    func coversAll(_ expected: String, of request: String) async throws -> Double {
        let answers = try await client.ask(["request": request, "expected": expected], pictures: [:], ["all_of_it": Self.allOfIt])
        return answers["all_of_it"]?.yes ?? 1
    }

    static let coming: [String: Any] = [
        "type": "noul",
        "instructions": "`screen` is the front window of a Mac. Is something in it still loading, being worked out or on its way, so that it may soon look different by itself?",
        "criteria": ["true": "A page is blank or half there, a spinner or progress bar shows, or it is someone else's turn.", "false": "Everything is there and it waits for the user. Adverts and pictures that change by themselves don't count."]
    ]

    static let sameJob: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` go on with `job_so_far`?",
        "criteria": ["true": "It continues, repeats, changes or asks about the same piece of work, or only makes sense along with it.",
                     "false": "It starts a separate piece of work, in the same place or another."]
    ]

    /// Of 30 things asked of Pilot none scored above 0.65; talk between people mostly above 0.8 (18 December
    /// 2026, jev-1.16.0). What's in between goes the long way.
    static let toSomeoneElse: [String: Any] = [
        "type": "noul",
        "instructions": "`user_said` was picked up by the microphone of a Mac that is worked by talking to an assistant. Was it said to another person, or to nobody, rather than to the assistant?",
        "criteria": ["true": "It is talk between people, on the phone or in the room, or someone thinking aloud: it only makes sense as said to a person, such as a question about food, plans or feelings.",
                     "false": "It asks for something an assistant on a Mac can do, look up, answer or write, or it answers or corrects the assistant."]
    ]
    nonisolated static let sureItIsTalk = 0.75

    /// "Hello Skyfall, how are you?" got no answer at all: it isn't a request, but it's said to Skyfall
    /// (18 December 2026). Claude answers those, in a sentence.
    static let greetsMe: [String: Any] = [
        "type": "noul",
        "instructions": "Is `user_said` said to the assistant itself, such as greeting it, asking how it is or whether it can hear, or asking it a question?",
        "criteria": ["true": "It talks to the assistant and expects an answer from it.",
                     "false": "It asks for something to be done, or is a stray word, thinking aloud or talk with someone else."]
    ]

    // What kind of job a request makes, for the job as a whole (see PilotPace).
    static let walkThrough: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` ask to be taken through something one part after another, such as a tour, slides, a story or a set of results?",
        "criteria": ["true": "They want to be shown it part by part, with time to see each part, from the start or from where it is.",
                     "false": "They want something done, opened, found or changed, a single thing shown, or only for what's already going on to keep going."]
    ]
    /// "Keep going" after a tour was stopped carries the tour on; "Open up that first video" doesn't.
    /// The tour's pace stuck to six later requests and held a message back 8 s before it was sent
    /// (19 December 2026). On jev-1.16.0, six such words were 0.98 and up; seven new requests 0.09 and under.
    static let carriesOn: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` only ask for what was already going on to carry on from where it is?",
        "criteria": ["true": "It says to keep going, continue, carry on or go on to the next part, and asks for nothing new.",
                     "false": "It asks for something new to be done, opened, found, shown or changed, even in the same app."]
    ]

    /// "Actually, put it back the way it was", after switching to dark mode: the quick click chose Light,
    /// but it had been Auto (19 December 2026). Only Claude knows how things were. On jev-1.16.0, five
    /// such requests were 0.98 and up; "go back to the previous page" and nine others 0.06 and under.
    static let back: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` ask to undo something, or to put something back to how it was before?",
        "criteria": ["true": "To do it you'd need to know how things were before, because it says to go back, undo or restore without naming the result.",
                     "false": "It says what it wants, such as a setting, a page or a button, even one called back or previous."]
    ]

    /// "Let's cancel this. I don't think you saved it to desktop." The quick click pressed Cancel and that
    /// was all: saving it to the Desktop was left undone (19 December 2026). On jev-1.16.0, one-click
    /// requests were 0.96 and up, the others 0.17 and under.
    static let oneClick: [String: Any] = [
        "type": "noul",
        "instructions": "Would one click on one control do everything `user_said` asks for, with nothing left to do or put right afterwards?",
        "criteria": ["true": "It asks for one click and nothing more, such as pressing a button or opening a tab.",
                     "false": "It asks for more than one thing, or says something is wrong that needs doing again or differently."]
    ]

    static let untilStopped: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` ask for something to go on and on, with no end other than the user saying stop?",
        "criteria": ["true": "Something is to be done every so often, or again and again, and no number of times or end is given.",
                     "false": "It ends by itself: it's done once, a number of times, or until something is finished."]
    ]
    static let timed: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` give a length of time or how often, such as every 15 seconds or for a minute?"
    ]
    /// A job that's over only once something is reached, however many steps that takes. Haiku called
    /// `done` one move into one, saying it would wait for the other side (18 December 2026).
    static let toAnEnd: [String: Any] = [
        "type": "noul",
        "instructions": "Does `user_said` give the assistant a goal to keep working at, over many steps, until an outcome is reached?",
        "criteria": ["true": "It's to be kept at until something is won, solved, completed or reached, however many steps or turns that takes.",
                     "false": "It's done in one go or a few steps, such as opening, finding, changing, showing or answering something, or it goes on until they say stop."]
    ]
    /// Asked when a job with a goal looks finished to Claude.
    static let goalReached: [String: Any] = [
        "type": "noul",
        "instructions": "`goal` is what the user asked the assistant to keep at. Does `screen` show that it has been reached, so that nothing is left to do for it?",
        "criteria": ["true": "`screen` shows it reached or over, such as a result, a final message or an end.",
                     "false": "It's still going on or only part done, or it waits for a next step, from the user or from someone else."]
    ]
    /// Asked when a job that goes to the end looks finished to Claude.
    static let wayOn: [String: Any] = [
        "type": "noul",
        "instructions": "Does `screen` have a control for going on to the next part of what it shows, such as a Next or Continue button or an arrow?",
        "criteria": ["true": "There is a button, arrow or link that moves on to more of it.",
                     "false": "It has come to its end, such as a last page, a summary or only a way back to the start, or there is nothing to move on to."]
    ]
    static let offersToCarryOn: [String: Any] = [
        "type": "noul",
        "instructions": "Does `message` offer to carry on with something, or ask whether to, instead of saying it has come to the end?"
    ]
    static let saysUnfinished: [String: Any] = [
        "type": "noul",
        "instructions": "Does `message` say that some of what it's about is still to come, such as that it hasn't started, is still playing, or hasn't reached the end?"
    ]
    /// Something playing or loading, as a person watching would see it. Telling it from the pixels alone
    /// fails on a slow film: it looked still after 1.4 s (18 December 2026).
    static let playing: [String: Any] = [
        "type": "noul",
        "instructions": "`screen` is the front window of a Mac. Is something in it still playing, loading or on its way, so that what's to be seen isn't all there yet?",
        "criteria": ["true": "A film, intro or animation is playing, a page is blank or half there, or a spinner or progress bar shows.",
                     "false": "Everything is there and it waits for the user, such as for a button to be clicked or a key pressed. Small things that keep moving by themselves in the background don't count."]
    ]

    static let alreadySo: [String: Any] = [
        "type": "noul",
        "instructions": "Does `screen` show that things are already the way `user_said` wants them?"
    ]

    /// Anything that can be pointed at, not only what can be clicked.
    static func thing(_ field: String) -> [String: Any] {
        ["box": ["type": "box", "instructions": "the one thing in `screen` that `\(field)` describes"],
         "seen": ["type": "noul", "instructions": "Does `screen` show the thing that `\(field)` describes?"]]
    }

    static func place(_ field: String) -> [String: Any] {
        ["box": ["type": "box", "instructions": "the one control in `screen` to click to do what `\(field)` asks"],
         "seen": ["type": "noul", "instructions": "Does `screen` show a control that does what `\(field)` asks when clicked?"]]
    }

    static func questions(apps: [String], site: Bool = false) -> [String: Any] {
        var questions = place("user_said")
        questions["already"] = alreadySo
        var kind = kind
        if site, var criteria = kind["criteria"] as? [String: String] {
            criteria["open_site"] = Self.site
            kind["criteria"] = criteria
        }
        questions["kind"] = kind
        questions["window"] = windowMove
        questions["talk"] = toSomeoneElse
        questions["walk"] = walkThrough
        questions["carry_on"] = carriesOn
        questions["greets"] = greetsMe
        questions["until_stop"] = untilStopped
        questions["timed"] = timed
        questions["to_an_end"] = toAnEnd
        questions["risky"] = ["type": "noul", "instructions": "Would doing what `user_said` asks send, post or publish something, pay, delete, or do something else that is hard to undo?"]
        questions["back"] = Self.back
        questions["one_click"] = Self.oneClick
        questions["little"] = ["type": "noul", "instructions": "Does `user_said` ask for only a small amount, such as a bit or a little?"]
        questions["thing"] = ["type": "box", "instructions": "the one thing in `screen` that `user_said` wants to be shown"]
        questions["thing_seen"] = ["type": "noul", "instructions": "Does `screen` show the thing that `user_said` wants to be shown?"]
        if !apps.isEmpty {
            questions["app"] = [
                "type": "choice",
                "instructions": "Which of the installed apps does `user_said` mean? The name may be misheard, so think of how it sounds.",
                "criteria": Dictionary(apps.map { ($0, $0) }, uniquingKeysWith: { first, _ in first })
            ]
        }
        return questions
    }

    // MARK: Deciding

    /// What one look at the window in front tells about something said.
    private struct Thought: Sendable {
        var window: PilotFrame, picture: PilotEncodedFrame
        var answers: [String: PilotJevClient.Answer]
        /// Where to click, if it's a click, and whether what to click says what it is.
        var point: CGPoint?, isLabelled = false
        /// Where the thing to show is, if it's that.
        var rect: CGRect?
        var milliseconds: Int
        /// What took how long, for the log.
        var laps = ""
    }
    private var prepared: (words: [String], at: Date, thought: Task<Thought?, Error>)?
    /// What the last request said about the job as a whole. nil when it couldn't be told.
    private(set) var heard: (walk: Double, untilStop: Double, timed: Double, toEnd: Double, carryOn: Double)?
    /// Where the click will be, as far as the first look tells. It's only used once it's certain that
    /// they're done talking.
    private var rough: CGPoint?, isDeciding = false

    /// Starts on something that's probably all they're going to say, while the pause after it lasts.
    func prepare(_ said: String, orMaybe other: String?, earlier: [String]) {
        let words = PilotEchoFilter.words(said)
        if let prepared, prepared.words == words, Date().timeIntervalSince(prepared.at) < 2 { return }
        prepared?.thought.cancel()
        rough = nil
        prepared = (words, Date(), Task { try await think(said, orMaybe: other, earlier: earlier) })
    }

    private func think(_ said: String, orMaybe other: String?, earlier: [String]) async throws -> Thought? {
        let clock = ContinuousClock(), began = clock.now
        let window = try await desk.frontWindow()
        guard let picture = await Self.encode(window) else { return nil }
        let seenAt = clock.now
        let written = Task { await PilotAccessibility.recognizeText(in: window, maxResults: 250) }
        // 255 choices is Jev's limit.
        let apps = Array(desk.appNames.prefix(250))
        var state: [String: Any] = ["user_said": said, "installed_apps": apps]
        if !earlier.isEmpty { state["earlier"] = Array(earlier.suffix(3)) }
        if let other { state["or_maybe_said"] = other }
        let answers = try await client.ask(state, pictures: ["screen": picture.jpeg], Self.questions(apps: apps, site: Self.address(in: said) != nil))
        let answeredAt = clock.now
        var thought = Thought(window: window, picture: picture, answers: answers, milliseconds: 0)
        if let kind = answers["kind"], kind.choice == "click", kind.confidence >= Self.sureOfKind, (answers["seen"]?.yes ?? 0) >= Self.sureItIsThere, let box = answers["box"] {
            if let box = box.box {
                rough = Self.point(box, in: window.displayBounds)
                if isDeciding, let rough { desk.aim(at: rough) }
            }
            let found = try await spot(box, in: window, field: "user_said", said, written: written)
            (thought.point, thought.isLabelled) = (found?.point, found?.isLabelled == true)
        }
        if let kind = answers["kind"], kind.choice == "point_out", kind.confidence >= Self.sureOfKind, (answers["thing_seen"]?.yes ?? 0) >= Self.sureItIsThere, let box = answers["thing"] {
            thought.rect = try await spot(box, in: window, field: "user_said", said, written: written, pointing: true).map { Self.snapped($0.rect) }
        }
        thought.milliseconds = (clock.now - began).milliseconds
        thought.laps = "look \((seenAt - began).milliseconds), answer \((answeredAt - seenAt).milliseconds), closer \((clock.now - answeredAt).milliseconds)"
        return thought
    }

    /// What to do about something the user just said. `step` is for the session log.
    func decide(_ said: String, earlier: [String], step: Int) async throws -> Decision {
        var early: Thought?
        isDeciding = true
        defer { isDeciding = false; rough = nil }
        if prepared?.words == PilotEchoFilter.words(said), let rough { desk.aim(at: rough) }
        if let prepared, prepared.words == PilotEchoFilter.words(said), Date().timeIntervalSince(prepared.at) < 4 { early = try? await prepared.thought.value }
        prepared = nil
        try Task.checkCancellation()
        let wasReady = early != nil
        heard = nil
        if early == nil { early = try await think(said, orMaybe: desk.alsoHeard, earlier: earlier) }
        guard let thought = early else { return .think }
        let window = thought.window, answers = thought.answers, apps = Array(desk.appNames.prefix(250)), site = Self.address(in: said)
        heard = (answers["walk"]?.yes ?? 0, answers["until_stop"]?.yes ?? 0, answers["timed"]?.yes ?? 0, answers["to_an_end"]?.yes ?? 0, answers["carry_on"]?.yes ?? 0)
        desk.stepBegan(step, scene: PilotScene(appName: PilotWindows.frontApp?.localizedName ?? "", windowTitle: PilotWindows.frontWindowTitle(), elements: []), frame: thought.picture)
        desk.recordInput(system: PilotClaudeBrain.system, text: "Jev was asked about: \(said)", thinking: "Jev")
        let kind = answers["kind"] ?? .init(), seen = answers["seen"]?.yes ?? 0, app = answers["app"] ?? .init(), talk = answers["talk"]?.yes ?? 0
        desk.note(String(format: "Jev: %@ %.2f · on screen %.2f · spot %.2f · to someone else %.2f · taken through %.2f · until stopped %.2f · time given %.2f · to an end %.2f", kind.choice, kind.confidence, seen, answers["box"]?.confidence ?? 0, talk, heard?.walk ?? 0, heard?.untilStop ?? 0, heard?.timed ?? 0, heard?.toEnd ?? 0)
            + (kind.choice == "open_app" ? String(format: " · %@ %.2f", app.choice, app.confidence) : "") + (wasReady ? " · asked during the pause (\(thought.milliseconds) ms: \(thought.laps))" : " · \(thought.laps)"))
        // In the middle of something it's more likely about that.
        if talk >= Self.sureItIsTalk, desk.goesOnWithJob != true { return .nothing }

        if kind.choice == "open_site", let site { return kind.confidence >= Self.sureOfSite ? .open(site) : .think }
        guard kind.confidence >= Self.sureOfKind else { return .think }
        switch kind.choice {
        case "click":
            if let back = answers["back"]?.yes, back >= Self.yes {
                desk.note(String(format: "Jev: it goes back to how things were (%.2f), which only Claude knows.", back))
                return .think
            }
            if let one = answers["one_click"]?.yes, one < 0.5 {
                desk.note(String(format: "Jev: there's more to it than one click (%.2f), so Claude does it.", one))
                return .think
            }
            // Clicking a switch that's already set would undo it: that needs a proper look.
            if let already = answers["already"]?.yes, already > Self.no {
                desk.note(String(format: "Jev: it may already be so (%.2f), so Claude looks first.", already))
                return .think
            }
            guard seen >= Self.sureItIsThere, let point = thought.point else { return .think }
            // One icon in a row of them is easily taken for the next: 0.96 and up when it was right, 0.83 when not.
            if !thought.isLabelled, seen < 0.9 { return .think }
            return .click(PilotClick(point: point, window: window), risky: (answers["risky"]?.yes ?? 0) >= 0.5)
        case "scroll_down", "scroll_up":
            let area = window.displayBounds
            // A bit is a few lines; otherwise most of a window, keeping some of what was there.
            let lines = (answers["little"]?.yes ?? 0) >= 0.5 ? 8 : max(8, Int((area.height * 0.7 / 36).rounded()))
            return .scroll(kind.choice == "scroll_up" ? .up : .down, lines: lines, at: CGPoint(x: area.midX, y: area.midY))
        case "window":
            guard let move = answers["window"], move.confidence >= Self.sureOfKind, let to = PilotWindowMove(rawValue: move.choice) else { return .think }
            return .window(to, little: (answers["little"]?.yes ?? 0) >= 0.5)
        case "point_out":
            return thought.rect.map(Decision.point) ?? .think
        case "open_app":
            return app.confidence >= Self.sureOfKind && apps.contains(app.choice) ? .open(app.choice) : .think
        case "nothing":
            // Said to Skyfall and waiting for an answer: Claude gives it.
            if (answers["greets"]?.yes ?? 0) >= Self.yes || PilotHeard.names(in: said), talk < Self.sureItIsTalk { return .think }
            return .nothing
        default:
            return .think
        }
    }

    /// The one web address in what was said, if there is exactly one.
    static func address(in said: String) -> String? {
        let words = said.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .punctuationCharacters) }
        let addresses = words.filter { !$0.contains("@") && PilotInstalledApps.webAddress($0) != nil }
        return addresses.count == 1 ? addresses[0].lowercased() : nil
    }

    // MARK: Checking clicks

    /// Whether a click seems to have registered, from how the window looks now. When Jev can't say,
    /// the benefit of the doubt: this check must never be what breaks something that works.
    func landed(_ click: PilotClick, now window: PilotFrame) async throws -> Bool {
        guard click.window.displayBounds.contains(click.point),
              let before = await Self.encode(click.window, ring: click.point), let after = await Self.encode(window) else { return true }
        do {
            let answer = try await client.ask([:], pictures: ["before": before.jpeg, "after": after.jpeg], ["landed": Self.landed])["landed"] ?? .init()
            desk.note(String(format: "Jev checked the click: %@ %.2f", answer.choice, answer.confidence))
            // Only a sure "still waiting" is a miss. Unsure answers came on clicks that had worked: a page still
            // loading after "Shorts", a drawing tool picked again (18 December 2026).
            return !(answer.choice == "waiting" && answer.confidence >= Self.sureItMissed)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            desk.note("Jev couldn't check the click: \(error.localizedDescription)")
            return true
        }
    }

    // MARK: What was expected

    /// `news`: something else came up on the screen first, such as a message or a new page.
    enum Expected: Equatable { case so, notSo, interrupted, news(String) }

    /// A wait at least this long is for something that comes by itself, not a check on what was just done.
    static let longWait: Duration = .seconds(10)

    /// Whether the screen shows `what`, giving it up to `limit` to become so. It only asks again
    /// when the screen has changed.
    ///
    /// A long wait also ends when words come up that weren't on the screen as it began and Jev, having
    /// seen them, still says no: Claude sees them. A moment told together with what Claude would do once
    /// it came (“the light turns green, with the car moving”) can never show before Claude acts, and was
    /// waited on for a minute after the moment had come and gone, and on into the next page (19 December 2026).
    func expects(_ what: String, within limit: Duration, watchesNews: Bool = true) async throws -> Expected {
        let clock = ContinuousClock()
        let began = clock.now
        var asked: Int?, askedAt = began, idle = 0
        let watch = watchesNews && limit >= Self.longWait ? PilotNewsWatch() : nil
        defer { watch?.stop() }
        // News is about the app the wait began in, not one the user went to meanwhile.
        let app = desk.frontAppName()
        while true {
            try Task.checkCancellation()
            // In a long wait nothing would be interrupted by hearing the user out.
            if desk.mustRethink || (desk.hasNewWords && clock.now - began > .seconds(2)) { return .interrupted }
            // Jev has seen the screen the news was read from, or a later one, and said no.
            if let news = watch?.news, let asked, news.sequence <= asked, desk.frontAppName() == app {
                desk.note("Something new showed while waiting: \(news.text)")
                return .news(news.text)
            }
            // Every window that's open, since what was asked may be about more than one.
            let view = try await desk.workspace()
            watch?.look(at: view)
            if asked != view.sequence, let picture = await Self.encode(view) {
                do {
                    let answers = try await client.ask(["expected": what], pictures: ["screen": picture.jpeg], ["shown": Self.shown, "coming": Self.coming]), yes = answers["shown"]?.yes ?? 0
                    asked = view.sequence
                    askedAt = clock.now
                    desk.note(String(format: "Jev checked “%@”: %.2f", what, yes))
                    if yes >= Self.sureItIsSo { return .so }
                    // Three looks in a row at something that's just waiting for the user: it isn't going to come,
                    // even if an advert keeps moving. Half a minute or more is for someone else's turn.
                    idle = (answers["coming"]?.yes ?? 1) <= Self.no ? idle + 1 : 0
                    if idle >= 3, limit < .seconds(30), clock.now - began > .milliseconds(2500) { return .notSo }
                } catch let error as URLError where error.code == .timedOut && clock.now - began < limit {}
            } else if limit <= .seconds(3), clock.now - askedAt >= .milliseconds(700) {
                // It has stood still since the last no: nothing more is coming.
                return .notSo
            }
            if clock.now - began >= limit { return .notSo }
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    /// For a job that goes on to the end: whether the window in front has a way on to more of it, and
    /// whether `message` offers to carry on instead of having got there.
    /// Whether a job with a goal is over: what the screen shows, and what Claude said as it finished.
    func goalAhead(_ goal: String, message: String) async throws -> PilotGoalCheck {
        let window = try await desk.frontWindow()
        guard let picture = await Self.encode(window) else { return PilotGoalCheck() }
        var questions: [String: Any] = ["reached": Self.goalReached]
        var state: [String: Any] = ["goal": goal]
        if !message.isEmpty {
            questions["offers"] = Self.offersToCarryOn
            questions["unfinished"] = Self.saysUnfinished
            state["message"] = message
        }
        let answers = try await client.ask(state, pictures: ["screen": picture.jpeg], questions)
        let found = PilotGoalCheck(reached: answers["reached"]?.yes ?? 0, offers: answers["offers"]?.yes ?? 0, unfinished: answers["unfinished"]?.yes ?? 0)
        desk.note(String(format: "Jev: goal reached %.2f · offers to carry on %.2f · says it isn't over %.2f", found.reached, found.offers, found.unfinished))
        return found
    }

    func moreAhead(_ message: String) async throws -> PilotAhead {
        let window = try await desk.frontWindow()
        guard let picture = await Self.encode(window) else { return PilotAhead() }
        var questions: [String: Any] = ["way_on": Self.wayOn, "playing": Self.playing]
        if !message.isEmpty {
            questions["offers"] = Self.offersToCarryOn
            questions["unfinished"] = Self.saysUnfinished
        }
        let answers = try await client.ask(message.isEmpty ? [:] : ["message": message], pictures: ["screen": picture.jpeg], questions)
        let found = PilotAhead(wayOn: answers["way_on"]?.yes ?? 0, playing: answers["playing"]?.yes ?? 0,
                               offers: answers["offers"]?.yes ?? 0, unfinished: answers["unfinished"]?.yes ?? 0)
        desk.note(String(format: "Jev: a way on to more %.2f · still playing %.2f · offers to carry on %.2f · says it isn't over %.2f", found.wayOn, found.playing, found.offers, found.unfinished))
        return found
    }

    /// How sure it is that something in the window in front is still playing or loading.
    func stillPlaying() async throws -> Double {
        let window = try await desk.frontWindow()
        guard let picture = await Self.encode(window) else { return 0 }
        return try await client.ask([:], pictures: ["screen": picture.jpeg], ["playing": Self.playing])["playing"]?.yes ?? 0
    }

    /// Whether a box is being written in, going by how the window looks. nil when it can't be asked.
    func isWriting(in window: PilotFrame) async -> Bool? {
        guard let picture = await Self.encode(window) else { return nil }
        return (try? await client.ask([:], pictures: ["screen": picture.jpeg], ["box": Self.writingBox]))?["box"].map { $0.yes >= Self.sureOfTheBox }
    }

    /// How each statement looks to it, all in one go. nil when it can't be asked.
    func glance(_ statements: [String], _ picture: Data) async -> [Bool]? {
        var questions: [String: Any] = [:]
        for (index, statement) in statements.enumerated() {
            questions["s\(index)"] = ["type": "noul", "instructions": "`screen` is the front window of a Mac as it looks right now. Is this true of it: \(statement)", "criteria": ["true": "It can be seen in `screen` that this is so.", "false": "`screen` shows something else, or doesn't show it."]]
        }
        guard let answers = try? await client.ask([:], pictures: ["screen": picture], questions) else { return nil }
        return statements.indices.map { (answers["s\($0)"]?.yes ?? 0) >= 0.6 }
    }

    // MARK: Sending

    /// Whether a click at `point`, or pressing Return when it's nil, would send something off. Only
    /// asked when the user hasn't asked for that. When Jev can't say, it counts as no.
    func wouldSend(at point: CGPoint?, least: Double = 0.6) async -> Bool {
        guard let window = try? await desk.frontWindow(), let picture = await Self.encode(window, ring: point) else { return false }
        let what = point == nil ? "The cursor is in the text that was typed last. Would pressing Return now" : "There is a red ring around what is about to be clicked. Would clicking it"
        let question: [String: Any] = ["type": "noul", "instructions": "`screen` is the front window of a Mac. \(what) send, post or submit what has been written, place an order or pay?",
                                       "criteria": ["true": "It goes out right away: a Send, Post, Submit, Pay or Order button, or Return in a box where people write messages.",
                                                    "false": "Nothing goes out: it opens, selects, searches, saves a draft, closes, or starts a new line in a document."]]
        let yes = (try? await client.ask([:], pictures: ["screen": picture.jpeg], ["sends": question]))?["sends"]?.yes ?? 0
        desk.note(String(format: "Jev: would that send something? %.2f", yes))
        return yes >= least
    }

    // MARK: While someone talks

    static let finished: [String: Any] = [
        "type": "noul",
        "instructions": "`said_so_far` is what someone has said aloud up to now, and they have just paused. Is it complete as it stands?",
        "criteria": ["true": "The sentence is whole: nothing has to follow for it to make sense.",
                     "false": "It breaks off partway: a word or the rest of the sentence is still to come."]
    ]

    /// What something said is for, when the cursor is in text. Several small questions, since "new
    /// line", "no, I said Tuesday" and "are you listening?" are told from text by different things.
    /// `use` weighs them. On 194 sentences that belong in a text, one was taken for something else; of
    /// 136 that ask for something, none was typed (17 December 2026, jev-1.16.0).
    static let aboutTheText: [String: [String: Any]] = {
        func ask(_ question: String, yes: String, no: String) -> [String: Any] {
            ["type": "noul", "instructions": "Someone works on their Mac by talking to an assistant. The cursor is in the text they are writing, and the assistant types what they say, unless it is said to the assistant itself. " + question, "criteria": ["true": yes, "false": no]]
        }
        return [
            "order": ask("Is `said` a command about this text, instead of words to type into it?",
                         yes: "It tells the assistant to change the text: start a new line, bullet, title or paragraph, add, replace, move, join or remove something, format it, or undo. While there is `selected_text`, a word like “remove” or “delete” is about that.",
                         no: "It is a sentence for the text. It tells, explains or asks a reader something, even when it talks about lines, titles or commands."),
            "does": ask("Is `said` a request for the assistant to do something on the computer other than in this text?",
                        yes: "It asks to open, close, send, save, search, play, scroll or go to something on the computer.",
                        no: "It is text to type, or a change to the text. An errand, a reminder or a message to someone belongs in the text, even when it starts with a verb."),
            "line": ask("Does `said` ask only for a new line to be started?",
                        yes: "It asks for the next line, bullet, point or paragraph to begin, and for nothing else. Right after `assistant_just_did` started one, “another one” or “again” asks for one more.",
                        no: "It is text to type, or it asks for something other than a new line."),
            "corrects": ask("Does `said` tell the assistant that something it already typed is wrong?",
                            yes: "It puts right a word or fact that was just typed.",
                            no: "It is the next thing to type, or a command about something else."),
            "aside": ask("Is `said` only about the assistant or the typing itself, so that it would be wrong to type it?",
                         yes: "It says they are done, want the assistant to stop or stop typing, or complains to or about the assistant.",
                         no: "It belongs in the text, or asks for something to be done."),
            "setup": ask("Does `said` tell the assistant to take down what they are going to say next, or how?",
                         yes: "It announces that they will now talk, list or dictate things and wants those written down.",
                         no: "It is itself something for the text, or asks for something else."),
            "about": ask("Does `said` tell the assistant what to write or pass on to someone, instead of being the very words that person should read?",
                         yes: "It speaks about the reader from outside, such as “tell her that I'm late” or “ask them if Friday works and send it”.",
                         no: "The reader could be sent `said` just as it is."),
            "hands": ask("Would it be strange to type `said` word for word, because part of it is meant for the assistant?",
                         yes: "Part of it tells the assistant what to do with the text, such as whom to tell, what to say, or to send it afterwards.",
                         no: "All of it is meant for whoever reads the text."),
            "to_me": ask("Is `said` said to the assistant itself, instead of being words for the text?",
                         yes: "It speaks to the assistant: calls it by name, greets it, asks whether it can hear, asks it what something on the screen is, or asks it to explain or do something.",
                         no: "It is a sentence for whoever reads the text, even when it is a question, or talks about an assistant, an app or a computer."),
            // "Add butter and tick off milk" went to the quick writer, which typed "Butter" onto the end of
            // "Bread" and ticked nothing (19 December 2026). On jev-1.16.0: 0.99 and up for three with
            // several changes, 0.09 and under for seven with one, or words to type.
            "several": ask("Does `said` ask for two or more separate changes to the text?",
                           yes: "It asks for more than one change, such as adding one thing and also changing, removing or ticking another.",
                           no: "It asks for one change, or it is words to type."),
            "goes_on": ask("They paused before `said`. Does `said` go on with the sentence at the end of `text_before_cursor`?",
                           yes: "The end of `text_before_cursor` was cut off by the pause, and `said` is the rest of that same sentence.",
                           no: "The sentence before it was whole, and `said` is a new sentence, item or thought of its own.")
        ]
    }()

    /// For apps that don't tell where the keyboard is. On 52 real screens every box that was being
    /// written in scored 0.90 and up, everything else 0.02 at most (17 December 2026).
    static let writingBox: [String: Any] = [
        "type": "noul",
        "instructions": "Is a box for writing a message, comment, email or document active in `screen`, with the keyboard in it?",
        "criteria": ["true": "Such a box is open and active, for example outlined, or with a cursor or half-written text in it.",
                     "false": "There is no such box, or only a search field, a game, a list, a video, a form with switches, or a page to read."]
    ]
    static let sureOfTheBox = 0.8

    nonisolated static func use(order: Double, does: Double, line: Double, corrects: Double, aside: Double, setup: Double = 0, about: Double = 0, hands: Double = 0, sends: Double = 0, toMe: Double = 0, named: Bool = false, words: Int) -> PilotHeard.Use {
        // "I'll list a few things, write them down": that has to be set up first.
        if setup >= 0.85 { return .request }
        if line >= 0.5, order >= 0.3 { return .newLine }
        // "Send it", "post that": in so few words it's hardly ever something to write.
        if sends >= 0.9, words <= 3 { return .request }
        // Said to Skyfall itself, by name or plainly: "Can you hear me?", "Is this app Claude?". Typed,
        // both of those went into the box that had the keyboard (18 December 2026).
        if named || toMe >= yes, order < 0.5 { return .request }
        // Named, and telling it what to write rather than being the words: "Hey Skyfall, put this into the
        // prompt: why did …" went to the quick writer, which typed the instruction in too (19 December 2026).
        if named, about >= yes { return .request }
        // "No, I said Tuesday" looks like text on its own.
        if corrects >= yes, order >= 0.2, does < 0.5 { return .edit }
        // A whole sentence about typing is more often something they are writing.
        if aside >= 0.9 && words <= 7 || aside >= yes && words <= 5 { return .aside }
        if does >= 0.5, does >= order { return .request }
        if order >= 0.5 { return .edit }
        // Two or three words, such as "send it", can be a bit of both. Text is below this on the two together.
        if order + does >= 0.65 { return .request }
        // "Tell Sam I'll be there at six, and send it." Of 100 sentences that belong in a text, none is above
        // 0.86 on both (18 December 2026).
        return about >= 0.9 && hands >= 0.9 ? .request : .words
    }

    /// How short, and how near to a command, something said has to be to let the model that sees the
    /// text decide. On 18 December 2026, on order, line and corrects together: the commands that had been
    /// typed scored 0.52 and up, sentences of text 0.01 to 0.17, and text that sounds like an order
    /// ("Delete the old files before Friday") 0.05 to 0.53. The model types those that are only words.
    static let fewWords = 8, maybeAboutTheText = 0.5

    /// From here on the second version is used. In 90 pairs from two runs it never got above 0.10 when the
    /// first was right; "Send it" over "Send age." got 0.52 (18 December 2026).
    static let sureItIsTheOther = 0.4

    /// Only asked while Pilot's message is on screen. Said to Pilot in the middle of a job, "dismiss your
    /// latest message" was taken as being told to stop (18 December 2026).
    static let closesMessage: [String: Any] = [
        "type": "noul",
        "instructions": "`assistant_message` is the assistant's own last message, showing on screen. Does `said` ask for that message to be closed, hidden or got out of the way?",
        "criteria": ["true": "It asks to close, dismiss, hide or clear away the assistant's message, and nothing else.",
                     "false": "It asks for something else, answers or talks about what the message says, or is about other text, such as what's being written."]
    ]
    static let sureItClosesTheMessage = 0.8

    static let sends: [String: Any] = [
        "type": "noul",
        "instructions": "Does `said` tell the assistant to send, post, submit, order or pay for something?",
        "criteria": ["true": "The user wants it to go out now, such as “send it” or “and post that”.",
                     "false": "Nothing is to go out: it says not to yet, only asks for something to be written, or is about something else."]
    ]

    /// What Pilot knows at the moment something is said.
    struct Moment {
        /// What Pilot just asked, if it's waiting for an answer.
        var question: String?
        var field: PilotField?
        /// The other speech engine's version, or the same words with one of the user's names in them.
        var orMaybe: String?
        var names: [String] = []
        /// The apps that are open. "Go back to court" was Claude, and "Open court" too (18 December 2026).
        var apps: [String] = []
        var justDid: [String] = []
        /// What the last job was about.
        var job: [String] = []
        /// The app in front and its window's title.
        var place = ""
        /// Words on the controls in the window in front, looked up only when the two engines disagree.
        /// "Look and logs", a tab in front of them, was taken as Parakeet's "Look and lock" (19 December
        /// 2026); with the tab names to go by, Jev chose right at 0.96.
        var onScreen: [String] = []
        /// The window in front, when only looking can tell whether `field` is being written in.
        var window: PilotFrame?
        /// Pilot's own message, while it's on screen.
        var message: String?
    }

    /// Everything that has to be known about what was said, in one go. Without a field with the
    /// keyboard in it, it's a request, or nothing: a look at the screen tells which.
    func heard(_ said: String, _ moment: Moment) async throws -> PilotHeard {
        // The speech engine ends whatever it hears with a full stop, and that makes half a sentence look
        // whole. Without any, 18 whole sentences all scored above 0.85 and 12 broken ones below 0.1.
        let words = said.hasSuffix(".") ? String(said.dropLast()) : said
        var state: [String: Any] = ["said": words, "said_so_far": words]
        var questions: [String: Any] = ["finished": Self.finished, "sends": Self.sends]
        if let question = moment.question { state["assistant_asked"] = question }
        if let message = moment.message {
            state["assistant_message"] = message
            questions["closes_message"] = Self.closesMessage
        }
        if !moment.justDid.isEmpty { state["assistant_just_did"] = moment.justDid }
        if !moment.job.isEmpty {
            state["job_so_far"] = moment.job
            state["user_said"] = words
            questions["same_job"] = Self.sameJob
        }
        var field = moment.question == nil ? moment.field : nil
        if let field {
            state["text_before_cursor"] = !field.isReadable ? "(not known)" : field.before.isEmpty ? "(nothing yet)" : String(field.shownBefore.suffix(400))
            // With words selected, "remove" is about them: on its own it looked like a word to type (18 December 2026).
            if field.isReadable, field.selection.length > 0 { state["selected_text"] = String(field.shown(field.selection).prefix(300)) }
            questions.merge(Self.aboutTheText) { old, _ in old }
        }
        var pictures: [String: Data] = [:]
        if field != nil, let window = moment.window {
            guard let picture = await Self.encode(window) else { throw PilotJevClient.Failure(errorDescription: "no picture") }
            pictures["screen"] = picture.jpeg
            questions["box"] = Self.writingBox
        }
        if let other = moment.orMaybe {
            if !moment.place.isEmpty { state["where"] = moment.place }
            if !moment.names.isEmpty { state["names_they_use"] = Array(moment.names.prefix(40)) }
            if !moment.apps.isEmpty { state["apps_open"] = Array(moment.apps.prefix(20)) }
            if !moment.onScreen.isEmpty { state["words_on_screen"] = Array(moment.onScreen.prefix(60)) }
            // On 17 pairs from the logs and made up, 16 right, and surer than when asked what's "more likely".
            questions["which"] = ["type": "choice", "instructions": "Two speech engines heard the same short sound and wrote it differently. One of them has it right. Which one is something a person would say to the assistant that works their Mac, or write, given `where` they are\(moment.names.isEmpty ? "" : ", the names in `names_they_use`")\(moment.apps.isEmpty ? "" : ", the apps in `apps_open`, whose names are easily misheard,")\(moment.onScreen.isEmpty ? "" : ", the words on screen in `words_on_screen`, which they may be naming,") and `text_before_cursor`?",
                                  "criteria": ["first": "“\(said)”: it makes sense", "second": "“\(other)”: it makes sense"]]
        }
        let answers = try await client.ask(state, pictures: pictures, questions)
        if moment.window != nil, (answers["box"]?.yes ?? 0) < Self.sureOfTheBox { field = nil }
        guard let finished = answers["finished"]?.yes else { throw PilotJevClient.Failure(errorDescription: "an answer was missing") }
        func yes(_ name: String) -> Double { answers[name]?.yes ?? 0 }
        var heard = PilotHeard(finished: finished, field: field, goesOn: answers["same_job"].map { $0.yes >= 0.5 }, sends: yes("sends") >= 0.5)
        heard.closesMessage = moment.message != nil && yes("closes_message") >= Self.sureItClosesTheMessage
        if let which = answers["which"], let other = moment.orMaybe {
            desk.note(String(format: "Jev: “%@” or “%@”: %@ %.2f", said, other, which.choice, which.confidence))
            heard.otherIsRight = which.choice == "second" && which.confidence >= Self.sureItIsTheOther
        }
        if field != nil {
            heard.toMe = yes("to_me")
            heard.named = PilotHeard.names(in: said)
            heard.use = Self.use(order: yes("order"), does: yes("does"), line: yes("line"), corrects: yes("corrects"), aside: yes("aside"), setup: yes("setup"), about: yes("about"), hands: yes("hands"), sends: yes("sends"), toMe: heard.toMe, named: heard.named, words: PilotEchoFilter.words(said).count)
            // Several changes at once are a job for Claude, which can click, tick and check.
            if heard.use == .edit, yes("several") >= Self.yes { heard.use = .request }
            // Nothing that's a new thought scored above 0.1, and what was cut in two mostly above 0.7.
            heard.continues = field?.isReadable == true && yes("goes_on") >= 0.4
            // A word or a few that could be about the text, such as "another one", "number two" or "remove", go
            // to the model that sees the text, which types them if they're only words. Typed as they were,
            // all of those were wrong (18 December 2026). Whatever is clearly text is typed at once as before.
            if heard.use == .words, !heard.continues, field?.isReadable == true, PilotEchoFilter.words(said).count <= Self.fewWords,
               yes("order") + yes("line") + yes("corrects") >= Self.maybeAboutTheText { heard.use = .edit }
            // "Type in please have a look at …": the first words are for Pilot, the rest for the text.
            heard.toldHow = heard.use == .words && yes("about") >= 0.5 && yes("hands") >= 0.6
            // In the middle of a job, in a box that can't be read, it's more likely about the job: "the first
            // one", "and write that I'm late". Typed there by mistake, nobody could tell what went wrong.
            if field?.isReadable == false, heard.goesOn == true, heard.use == .words || heard.use == .edit { heard.use = .request }
            heard.why = ["order", "does", "line", "corrects", "aside", "setup", "about", "hands", "to_me", "several", "goes_on"].map { String(format: "\($0) %.2f", yes($0)) }.joined(separator: ", ") + (moment.window == nil ? "" : String(format: ", box %.2f", yes("box")))
        }
        return heard
    }

    // MARK: New words

    /// What `said` means for `task`, which Pilot is in the middle of.
    func sense(of said: String, task: String, justDid: [String]) async throws -> PilotSense {
        let clock = ContinuousClock()
        let began = clock.now
        var state: [String: Any] = ["user_said": said, "current_task": task]
        if !justDid.isEmpty { state["assistant_just_did"] = justDid }
        let answers = try await client.ask(state, pictures: [:], Self.aboutNewWords)
        func yes(_ name: String) throws -> Double {
            guard let answer = answers[name] else { throw PilotJevClient.Failure(errorDescription: "an answer was missing") }
            return answer.yes
        }
        let sense = try Self.sense(ends: yes("ends"), otherJob: yes("other_job"), wrongNow: yes("wrong_now"), forLater: yes("for_later"), adds: yes("adds"), asks: yes("asks"), material: answers["material"]?.yes ?? 0, talk: answers["talk"]?.yes ?? 0)
        desk.trace(String(format: "Jev on “%@”: ends %.2f · other job %.2f · wrong now %.2f · for later %.2f · adds %.2f · asks %.2f · material %.2f · talk %.2f → %@ (%d ms)", said,
                          try yes("ends"), try yes("other_job"), try yes("wrong_now"), try yes("for_later"), try yes("adds"), try yes("asks"), answers["material"]?.yes ?? 0, answers["talk"]?.yes ?? 0,
                          sense.title, (clock.now - began).milliseconds))
        return sense
    }

    // MARK: Finding

    enum Found: Equatable {
        case at(PilotClick)
        case absent
        /// The click before this one did nothing, so there was no point in looking further.
        case missed
    }

    /// Where `what` is on screen, waiting up to `patience` for it to appear. `last` is a click that
    /// hasn't been checked yet: both questions are asked at once, about the same picture, so the
    /// check costs no time.
    func find(_ what: String, after last: PilotClick? = nil, patience: Duration = .seconds(5)) async throws -> Found {
        let clock = ContinuousClock()
        let began = clock.now
        let deadline = began + patience
        var unchecked = last
        while true {
            try Task.checkCancellation()
            let window = try await desk.frontWindow()
            // As long as nothing at all has moved, the click can't have done anything yet.
            if unchecked == nil || desk.hasReacted, let picture = await Self.encode(window) {
                let check = unchecked.map { click in Task { try await landed(click, now: window) } }
                let answers: [String: PilotJevClient.Answer]
                do {
                    answers = try await client.ask(["click_on": what], pictures: ["screen": picture.jpeg], Self.place("click_on"))
                } catch let error as URLError where error.code == .timedOut && clock.now < deadline {
                    check?.cancel()
                    continue
                }
                if try await check?.value ?? true { unchecked = nil }
                let seen = answers["seen"]?.yes ?? 0
                desk.note(String(format: "Jev looked for “%@”: on screen %.2f · spot %.2f", what, seen, answers["box"]?.confidence ?? 0))
                if unchecked == nil, seen >= Self.sureItIsThere, let box = answers["box"], let spot = try await spot(box, in: window, field: "click_on", what) {
                    return .at(PilotClick(point: spot.point, window: window))
                }
            }
            if desk.mustRethink { return .absent }
            if unchecked != nil, clock.now - began >= Self.patienceWithAClick { return .missed }
            if clock.now >= deadline { return .absent }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Where `what` is, to draw around it: its bounds on the display, or nil when it isn't on screen. Every
    /// window that's open is looked at: what's pointed at needn't be in the one in front.
    func locate(_ what: String, patience: Duration = .seconds(2)) async throws -> CGRect? {
        let clock = ContinuousClock(), deadline = clock.now + patience
        while true {
            try Task.checkCancellation()
            let view = try await desk.workspace()
            if let picture = await Self.encode(view) {
                let answers: [String: PilotJevClient.Answer]
                do {
                    answers = try await client.ask(["point_at": what], pictures: ["screen": picture.jpeg], Self.thing("point_at"))
                } catch let error as URLError where error.code == .timedOut && clock.now < deadline { continue }
                let seen = answers["seen"]?.yes ?? 0
                desk.note(String(format: "Jev looked for “%@” to show it: on screen %.2f · spot %.2f", what, seen, answers["box"]?.confidence ?? 0))
                if seen >= Self.sureItIsThere, let box = answers["box"], let found = try await spot(box, in: view, field: "point_at", what, pointing: true) {
                    return Self.snapped(found.rect)
                }
            }
            if desk.mustRethink || clock.now >= deadline { return nil }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The middle of the box, after a closer look around it if Jev wasn't sure.
    private func spot(_ answer: PilotJevClient.Answer, in window: PilotFrame, field: String, _ words: String, written: Task<[PilotElement], Never>? = nil, pointing: Bool = false) async throws -> (point: CGPoint, isLabelled: Bool, rect: CGRect)? {
        guard let box = answer.box else { return nil }
        let first = Self.point(box, in: window.displayBounds), firstRect = Self.rect(box, in: window.displayBounds)
        // Something small, such as one of a row of tick boxes, gets a closer look whatever it says:
        // a few pixels off is the one next to it.
        let isSmall = min(box.width * window.displayBounds.width, box.height * window.displayBounds.height) < 60
        guard answer.confidence < Self.sureOfSpot || isSmall else { return (first, false, firstRect) }
        let close = window.cropped(to: Self.closerArea(around: box, in: window.displayBounds))
        // Two buttons side by side are easily taken for one. What's written on them tells them apart.
        let around = CGRect(x: window.displayBounds.minX + box.minX * window.displayBounds.width, y: window.displayBounds.minY + box.minY * window.displayBounds.height,
                            width: box.width * window.displayBounds.width, height: box.height * window.displayBounds.height).insetBy(dx: -90, dy: -30).intersection(window.displayBounds)
        guard let picture = await Self.encode(close) else { return (first, false, firstRect) }
        let read: [PilotElement]
        if let written { read = await written.value.filter { around.intersects($0.frame) } } else { read = await PilotAccessibility.recognizeText(in: window.cropped(to: around), maxResults: 12) }
        var labels: [String: CGRect] = [:]
        for word in read.prefix(12) where !word.label.isEmpty && word.label.count <= 60 { labels[word.label] = word.frame }
        var questions = pointing ? Self.thing(field) : Self.place(field)
        if labels.count > 1 {
            questions["label"] = pointing
                ? ["type": "choice", "instructions": "Which of these, read off the screen around there, is written on the thing that `\(field)` describes?", "criteria": labels.mapValues { _ in NSNull() as Any }]
                : ["type": "choice", "instructions": "Which of these, read off the screen around there, is the control to click to do what `\(field)` asks?", "criteria": labels.mapValues { _ in NSNull() as Any }]
            questions["has_label"] = pointing
                ? ["type": "noul", "instructions": "Is the thing that `\(field)` describes made of words, or a button, link, tab or item with words on it?",
                   "criteria": ["true": "The words are the thing itself, or on it.", "false": "It's an icon, picture, switch, tick box, slider, empty field or a part of a picture, even when words next to it say what it is."]]
                : ["type": "noul", "instructions": "Is the one control to click to do what `\(field)` asks a button, link, tab or item with words on the control itself?",
                   "criteria": ["true": "The words are on it.", "false": "It's an icon, picture, switch, tick box, slider or empty field, even when words next to it say what it's for."]]
        }
        let answers = try await client.ask([field: words], pictures: ["screen": picture.jpeg], questions)
        if let label = answers["label"], label.confidence >= Self.sureOfKind, (answers["has_label"]?.yes ?? 0) >= Self.yes, let place = labels[label.choice] {
            desk.note(String(format: "Jev: it's the one that says “%@” (%.2f)", label.choice, label.confidence))
            return (CGPoint(x: place.midX, y: place.midY), true, place)
        }
        guard let second = answers["box"]?.box else { return (first, false, firstRect) }
        return (Self.point(second, in: close.displayBounds), false, Self.rect(second, in: close.displayBounds))
    }

    /// A box Jev gives, as parts of `area`, on the display.
    static func rect(_ box: CGRect, in area: CGRect) -> CGRect {
        CGRect(x: area.minX + box.minX * area.width, y: area.minY + box.minY * area.height, width: box.width * area.width, height: box.height * area.height)
    }

    /// The control or item that's there, as the app itself tells its edges, when that's about the same thing.
    nonisolated static func snapped(_ rect: CGRect) -> CGRect {
        guard let told = PilotAccessibility.itemFrame(at: CGPoint(x: rect.midX, y: rect.midY)) else { return rect }
        return fits(told, rect) ? told : rect
    }

    /// Whether what the app tells is the thing Jev saw, not the panel around it or one letter of it.
    nonisolated static func fits(_ told: CGRect, _ seen: CGRect) -> Bool {
        let shared = told.intersection(seen)
        guard !shared.isNull else { return false }
        let area = { (r: CGRect) in r.width * r.height }
        return area(shared) / max(area(told), area(seen), 1) >= 0.3 && area(told) <= area(seen) * 5
    }

    /// Half the window each way, around the box, kept inside the window.
    static func closerArea(around box: CGRect, in area: CGRect) -> CGRect {
        let x = min(max(box.midX - 0.25, 0), 0.5), y = min(max(box.midY - 0.25, 0), 0.5)
        return CGRect(x: area.minX + x * area.width, y: area.minY + y * area.height, width: area.width / 2, height: area.height / 2)
    }

    static func point(_ box: CGRect, in area: CGRect) -> CGPoint {
        CGPoint(x: area.minX + box.midX * area.width, y: area.minY + box.midY * area.height)
    }

    /// Enlarged if it's small: Jev misses things that are only a few pixels across. `ring` (a point
    /// on the display) gets a red circle around it.
    private static func encode(_ frame: PilotFrame, ring: CGPoint? = nil) async -> PilotEncodedFrame? {
        await Task.detached(priority: .userInitiated) {
            let width = CGFloat(frame.image.width), height = CGFloat(frame.image.height)
            guard width > 0, height > 0 else { return nil }
            let scale = pictureSize / max(width, height)
            // Jev takes pictures of at least 280 pixels a side.
            let size = CGSize(width: max(280, (width * scale).rounded()), height: max(280, (height * scale).rounded()))
            guard var image = PilotFrameEncoder.scale(frame.image, to: size) else { return nil }
            if let ring, let marked = circled(image, at: CGPoint(x: (ring.x - frame.displayBounds.minX) / frame.displayBounds.width * size.width,
                                                                 y: (ring.y - frame.displayBounds.minY) / frame.displayBounds.height * size.height)) { image = marked }
            guard let jpeg = PilotFrameEncoder.jpegData(image, quality: 0.75) else { return nil }
            return PilotEncodedFrame(jpeg: jpeg, pixelSize: size, displayBounds: frame.displayBounds, capturedAt: frame.capturedAt, sequence: frame.sequence)
        }.value
    }

    nonisolated private static func circled(_ image: CGImage, at point: CGPoint) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setStrokeColor(CGColor(red: 1, green: 0, blue: 0.1, alpha: 1))
        context.setLineWidth(4)
        context.strokeEllipse(in: CGRect(x: point.x - 18, y: CGFloat(image.height) - point.y - 18, width: 36, height: 36))
        return context.makeImage()
    }
}

/// Reads the screen through a long wait and keeps what has come up on it since the wait began.
@MainActor
final class PilotNewsWatch {
    /// New words that make news.
    let enough: Int
    private var before: [String]?
    private var reading: Task<Void, Never>?
    private var readAt: ContinuousClock.Instant?
    /// What's new, the screen it was read from, and how many new words it has.
    private(set) var news: (text: String, sequence: Int, words: Int)?

    init(enough: Int = PilotPace.newsWords) { self.enough = enough }

    /// The screen as it is now: read, unless a reading is still going on or one was made a moment ago.
    func look(at view: PilotFrame) {
        let now = ContinuousClock.now
        guard news == nil, reading == nil, readAt.map({ now - $0 >= PilotPace.readEvery }) ?? true else { return }
        readAt = now
        reading = Task { [weak self] in
            let lines = await PilotAccessibility.recognizeText(in: view, maxResults: 300).map(\.label)
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            self.read(lines, sequence: view.sequence)
        }
    }

    /// The first reading is how it was; any after it may bring news.
    func read(_ lines: [String], sequence: Int) {
        guard let before else { self.before = lines; return }
        let found = PilotPace.news(lines, since: before)
        guard found.words >= enough else { return }
        let text = found.lines.joined(separator: " / ")
        news = (text.count > 200 ? String(text.prefix(199)) + "…" : text, sequence, found.words)
    }

    func stop() { reading?.cancel() }
}
