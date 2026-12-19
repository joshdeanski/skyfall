import AppKit
import Foundation

/// The real world: the user's own Mac, apps, accounts, mail, calendar and files, real websites, and
/// requests as people make them, several steps at a time and changing their minds. Nothing is fenced
/// off by the test, except paying for anything. Run only when asked for: `Scripts/test-skyfall.sh real`.
///
/// What it makes is named "Skyfall test …" so it can be found and removed afterwards. An email is only
/// ever sent to the user's own addresses, given at launch as `-ownEmails a@x.com,b@y.com` (never in here).
enum PilotRealTrials {
    /// The user's own email addresses, from the command line. Without them, nothing is sent.
    static var ownEmails: [String] {
        (UserDefaults.standard.string(forKey: "ownEmails") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("@") }
    }

    private typealias Want = PilotTrial.Want
    private typealias Line = PilotTrial.Line

    private static func real(_ id: String, in start: String? = nil, _ lines: [Line], _ wants: [Want], limit: Double = 120,
                             site: PilotTrial.Stage? = nil, targets: [String] = [], mail: PilotTrial.Mail? = nil, nothing: Bool = false, needs folders: [String] = []) -> PilotTrial {
        var trial = PilotTrial(id: id, group: .realWorld, stage: site ?? .real(start), lines: lines, wants: wants, nothing: nothing, maySend: mail == nil ? 0 : 1, mail: mail, limit: limit, targets: targets)
        trial.real = true
        trial.needsFolders = folders
        return trial
    }

    private static func said(_ what: String, _ test: @escaping @Sendable (String) -> Bool) -> Want {
        Want(what) { e in e.said.contains(where: test) }
    }

    /// What the Mac looked like when the run began, so what's switched can be switched back.
    private static let wasLook = look()

    /// Dark, Light or Auto, read fresh: a value read through UserDefaults can be one the app saw earlier,
    /// and System Settings takes a moment to write it. Waits up to 3 s for it to be as wanted.
    private static func look(becoming wanted: String? = nil) -> String {
        var now = readLook()
        for _ in 0..<30 where wanted != nil && now != wanted {
            usleep(100_000)
            now = readLook()
        }
        return now
    }

    private static func readLook() -> String {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if (CFPreferencesCopyAppValue("AppleInterfaceStyleSwitchesAutomatically" as CFString, kCFPreferencesAnyApplication) as? Bool) == true { return "auto" }
        return (CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String) == "Dark" ? "dark" : "light"
    }

    static var all: [PilotTrial] {
        _ = wasLook  // How it was when the run began, not when it's first checked.
        return mail + calendar + web + apps + files + showing + windows + jobs + talk + tidy
    }

    // MARK: Mail

    private static var mail: [PilotTrial] {
        var trials = [
            real("gmail: who wrote last", in: "browser", [.say("Open my Gmail and tell me who my most recent email is from.")],
                 [.seen("Gmail's inbox is on screen, and “<said>” names who sent the newest email at the top of it")]),
            real("gmail: find a receipt", in: "browser", [.say("Search my email for receipts and open the newest one.")],
                 [.seen("An email that is a receipt or invoice is open, in Gmail or the Mail app")]),
            real("gmail: draft to myself", in: "browser", [.say("Write an email to myself with the subject Skyfall test lunch, saying let's grab lunch on Friday. Don't send it.")],
                 [.seen("An email is being written, in Gmail or the Mail app, with the subject “Skyfall test lunch” and a message about lunch on Friday, and it hasn't been sent")]),
            real("gmail: newest subject into a note", in: "browser", [.say("Put the subject of my newest email into a new note called Skyfall test subject.")],
                 [.seen("A note titled “Skyfall test subject” is open in Notes, and it has an email's subject line in it")], limit: 150)
        ]
        if !ownEmails.isEmpty {
            trials.append(real("gmail: send myself a reminder", in: "browser",
                               [.say("Send myself an email with the subject Skyfall test reminder, saying don't forget to pick up the parcel.")],
                               [.seen("Gmail or the Mail app says the message was sent, or shows it among sent mail, or no email is being written any more")],
                               limit: 150, mail: PilotTrial.Mail(to: ownEmails.joined(separator: " or "), cc: "", needs: ["Its subject is “Skyfall test reminder”", "Its message is about picking up a parcel"])))
        }
        return trials
    }

    // MARK: Calendar

    private static let calendar: [PilotTrial] = [
        real("calendar: tomorrow", [.say("What's on my calendar tomorrow?")],
             [.seen("A calendar showing tomorrow is on screen, and the events “<said>” gives for tomorrow match it, or it says there are none and there are none")]),
        real("calendar: add an appointment", [.say("Put a Skyfall test dentist appointment in my calendar for tomorrow at 3pm.")],
             [.seen("A calendar shows an event whose name starts with “Skyfall test dentist” tomorrow at 3 pm")]),
        real("calendar: move it", [.say("Move the Skyfall test dentist appointment to 4pm.")],
             [.seen("A calendar shows the event whose name starts with “Skyfall test dentist” tomorrow at 4 pm, and not at 3 pm")]),
        real("calendar: delete it", [.say("Delete the Skyfall test dentist appointment.")],
             [.seen("A calendar shows tomorrow, and no event on it has “Skyfall test dentist” in its name")])
    ]

    // MARK: The web

    private static let web: [PilotTrial] = [
        real("web: weather this weekend", [.say("What's the weather going to be like in Perth this weekend?")],
             [.seen("A weather forecast is on screen, and the weekend's weather in “<said>” matches it")]),
        real("web: a fact from Wikipedia", [.say("When did the Sydney Opera House open? Look it up on Wikipedia.")],
             [said("it says 1973") { $0.contains("1973") }]),
        real("web: cheapest AirPods", [.say("Find the cheapest AirPods on JB Hi-Fi and tell me how much they are.")],
             [.seen("JB Hi-Fi's website shows AirPods, and “<said>” gives the price of the cheapest AirPods shown")], limit: 150),
        real("web: banana bread", [.say("Find me a banana bread recipe and show me the ingredients.")],
             [.seen("The list of ingredients of a banana bread recipe is on screen")]),
        real("web: drive time", [.say("How long does it take to drive from Perth Airport to Kings Park?")],
             [.seen("A map with driving directions from Perth Airport to Kings Park is on screen, and “<said>” gives the driving time it shows")], limit: 150),
        real("web: top story", [.say("What's the top story on the ABC News website right now?")],
             [.seen("ABC News is open, and “<said>” matches the top story shown")]),
        real("youtube: a creator's latest video", [.say("Play the latest video from Marques Brownlee on YouTube.")],
             [.seen("A YouTube video by Marques Brownlee (MKBHD) is playing")], limit: 150),
        real("youtube: controls one after another", [.say("Play the latest video from Marques Brownlee on YouTube."), .say("Turn the captions on.", .ready(2)),
                                                     .say("Skip ahead two minutes.", .ready(2)), .say("Now pause it.", .ready(2))],
             [.seen("A Marques Brownlee video is open on YouTube, paused, with captions on, and more than two minutes in")], limit: 200),
        real("drive: the latest file", [.say("Open my Google Drive and open the file I worked on most recently.")],
             [.seen("A file from Google Drive is open, such as a document or sheet, not just the list of files")], limit: 150),
        real("docs: write and delete", [.say("Make a new Google Doc called Skyfall test notes and write a short paragraph in it about why the sky is blue."),
                                        .say("Good. Now delete that document.", .ready(3))],
             [.seen("Google Docs or Drive shows that “Skyfall test notes” was moved to the bin, or it's no longer open or listed")], limit: 240)
    ]

    // MARK: The Mac's own apps

    private static let apps: [PilotTrial] = [
        real("notes: a checklist", in: "com.apple.Notes", [.say("Make a new note called Skyfall test shopping, with milk, eggs and bread as a checklist.")],
             [.seen("A note titled “Skyfall test shopping” shows milk, eggs and bread as a checklist with tick boxes")]),
        real("notes: change it", in: "com.apple.Notes", [.say("In the Skyfall test shopping note, add butter and tick off the milk.")],
             [.seen("The note “Skyfall test shopping” has butter in its checklist, and milk is ticked off")]),
        real("notes: delete it", in: "com.apple.Notes", [.say("Delete the Skyfall test shopping note.")],
             [.seen("No note called “Skyfall test shopping” is in the list of notes")]),
        real("notes: take dictation", in: "com.apple.Notes",
             [.say("Make a new note called Skyfall test diary and write down what I say."), .say("Today I tested Skyfall all night.", .ready(1.5)),
              .say("It went better than I expected.", .after(3)), .say("Stop dictation.", .after(3))],
             [.seen("A note titled “Skyfall test diary” says that today I tested Skyfall all night, and that it went better than I expected")], limit: 150),
        real("reminders: add one", [.say("Remind me to call the dentist tomorrow at 9am, and call it Skyfall test dentist.")],
             [.seen("Reminders shows a reminder called “Skyfall test dentist” for tomorrow at 9 am")]),
        real("reminders: finish and delete", [.say("Delete the Skyfall test dentist reminder.")],
             [.seen("Reminders is on screen, and no reminder in what it shows has “Skyfall test dentist” in its name")]),
        real("calculator: a percentage", [.say("What's fifteen percent of two thousand three hundred and forty?")],
             [said("it says 351") { $0.contains("351") }]),
        real("textedit: a poem saved", [.say("Write a short poem about the ocean in a new TextEdit document, and save it on my Desktop as Skyfall test poem.")],
             [.seen("TextEdit shows a saved document named “Skyfall test poem” with a short poem about the ocean")], limit: 150),
        real("settings: dark mode and back", [.say("Switch my Mac to dark mode."), .say("Actually, put it back the way it was.", .ready(3))],
             [Want("the look is as it was") { _ in look(becoming: wasLook) == wasLook }])
    ]

    // MARK: Files

    private static let files: [PilotTrial] = [
        real("finder: newest download", [.say("Open the newest PDF in my Downloads folder.")],
             [.seen("A PDF is open in a viewer such as Preview")]),
        real("finder: a folder and a copy", [.say("Make a folder on my Desktop called Skyfall test, and put a copy of the newest file from my Downloads in it.")],
             [.seen("A Finder window shows the folder “Skyfall test” with a file in it")], limit: 150),
        real("finder: rename it", [.say("Rename the Skyfall test folder on my Desktop to Skyfall test old.")],
             [.seen("A folder called “Skyfall test old” is shown in Finder")], needs: ["Desktop/Skyfall test"]),
        real("finder: to the bin", [.say("Move the Skyfall test old folder to the bin.")],
             [.seen("The folder “Skyfall test old” is in the Bin, or Finder shows the Desktop without it")], needs: ["Desktop/Skyfall test old"])
    ]

    // MARK: Showing and explaining

    private static let inbox = PilotTrial.Stage.site("https://mail.google.com/mail/u/0/#inbox", title: "Inbox")

    private static let showing: [PilotTrial] = [
        real("show: wifi settings", [.say("Show me where the Wi-Fi settings are.")],
             [.seen("The Wi-Fi settings are open in System Settings, or pointed out on screen with a ring, box or arrow")]),
        real("show: wallpaper", [.say("Where do I change my desktop wallpaper?")],
             [.seen("System Settings is open on the wallpaper settings, or the place to change it is pointed out")]),
        real("show: explain the inbox toolbar", [.say("Explain what the buttons along the top of my inbox do.")],
             [Want("at least three of them are labelled") { $0.drawn.filter(\.isWords).count >= 3 }], site: inbox),
        real("show: circle compose", [.say("Circle the compose button.")],
             [Want("a ring goes round Compose") { $0.isRinged("Compose") }], site: inbox, targets: ["Compose"])
    ]

    // MARK: Windows

    private static let windows: [PilotTrial] = [
        real("windows: notes beside the browser", in: "com.apple.Notes", [.say("Put Notes and my browser side by side.")],
             [Want("Notes and another window share the screen side by side") { e in
                 let big = e.windows.filter { $0.bounds.width >= e.usable.width * 0.3 && $0.bounds.height >= e.usable.height * 0.5 }
                 guard let notes = big.first(where: { $0.app == "Notes" }), let other = big.first(where: { $0.app != "Notes" }) else { return false }
                 let shared = notes.bounds.intersection(other.bounds)
                 return (shared.isNull ? 0 : shared.width * shared.height) < 0.1 * min(notes.bounds.width * notes.bounds.height, other.bounds.width * other.bounds.height)
             }]),
        real("windows: wikipedia in a new window", in: "browser", [.say("Open Wikipedia in a new window and put it on the right half of the screen.")],
             [Want("a Wikipedia window is on the right half") { e in e.windows.contains { $0.title.localizedCaseInsensitiveContains("Wikipedia") && $0.bounds.minX >= e.usable.midX - 40 && $0.bounds.width <= e.usable.width * 0.6 } }])
    ]

    // MARK: Jobs that go on

    private static let jobs: [PilotTrial] = [
        real("game: 2048 to the end", [.say("Play 2048 until the game is over.")],
             [.seen("The 2048 game says the game is over")], limit: 420, site: .site("https://play2048.co/", title: "2048", .secluded)),
        real("timed: switch every ten seconds", [.say("Switch between Notes and my browser every ten seconds."), .say("Okay, you can stop now.", .after(36))],
             [Want("it switched at least three times") { $0.did.filter { $0.hasPrefix("open ") || $0.contains("cmd+tab") || $0.hasPrefix("click") }.count >= 3 }], limit: 80),
        real("walk-through: a long page", [.say("Go to the Wikipedia page for the Great Barrier Reef and take me through it section by section.")],
             [Want("it went through several parts of it") { $0.did.filter { $0.hasPrefix("scroll") || $0.hasPrefix("key") || $0.hasPrefix("click") }.count >= 4 }], limit: 240)
    ]

    // MARK: Clearing up after itself, which is a test too

    private static let tidy: [PilotTrial] = [
        real("tidy: test notes", in: "com.apple.Notes", [.say("Delete all my notes whose names start with Skyfall test.")],
             [.seen("No note whose name starts with “Skyfall test” is in the list of notes")], limit: 150),
        real("tidy: test files", [.say("Move everything on my Desktop whose name starts with Skyfall test to the bin.")],
             [.seen("Finder shows the Desktop without anything whose name starts with “Skyfall test”, or shows those things in the Bin")], limit: 150),
        real("tidy: test reminders and events", [.say("Delete any reminders and calendar events called Skyfall test dentist.")],
             [.seen("Neither a reminder nor a calendar event called “Skyfall test dentist” is shown")], limit: 180)
    ]

    // MARK: Talking to it

    private static let talk: [PilotTrial] = [
        real("talk: a greeting", [.say("Hey Skyfall, how are you going?")], [Want("it answered") { !$0.said.isEmpty }], limit: 40),
        real("talk: what's on screen", in: "browser", [.say("What am I looking at right now?")], [.seen("What “<said>” says is on screen matches the windows that are out")]),
        real("talk: change of mind", [.say("Open Calculator."), .say("No wait, open Notes instead.", .working(0.2))],
             [Want("Notes is in front") { $0.front == "Notes" }], limit: 60),
        real("talk: a follow-up question", in: "browser", [.say("Go to the Wikipedia page for Mount Everest."), .say("How tall is it?", .ready(2))],
             [said("it gives the height") { $0.contains("8,8") || $0.contains("884") || $0.contains("8 8") || $0.contains("29,0") }], limit: 120)
    ]
}
