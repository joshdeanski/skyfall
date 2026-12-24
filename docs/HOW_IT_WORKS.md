# How Skyfall works

Skyfall started as "Pilot", a mode inside a Mac chat app, which is why most of its types are called
`Pilot…`. This is a map for anyone working on it.

## The goal

It should feel as if a quick person has taken over the Mac: things happen about as fast as you could do them
yourself, visibly, the way a person would do them (the app's own search and links, not made-up shortcuts), and
it understands what you meant. Every change is judged against that, and against the screen test (below), not
against unit tests passing.

## One request, step by step

1. **Hearing it.** The microphone runs through an echo-cancelled audio session (`LiveAudioSession`). A speech
   gate cuts phrases at pauses (`PilotEar`). Apple's on-device engine writes words live; when Parakeet is
   installed it has the final say, and a phrase only counts if both heard something, which gets rid of
   invented words in noise (`PilotVoice`). What the Mac itself is playing is filtered out (`PilotSystemAudioListener`).
   Typing goes the same way from the box in the pill.
2. **What it's for.** Jev (TypeSafe's quick model) is asked, in one request, whether the sentence is finished,
   whether it's words to type (only with typing what's said turned on in Settings; it's off by default), a
   change to the text, something said to someone else, or a request; what kind of request; and what it would
   take (`PilotJev.heard`, `PilotJev.prepare`). A sentence ending on "with", "and", "about" and the like is
   always waited on. A word after "go to" or "open" that sounds like exactly one open app's name becomes that
   app ("go to court" with Claude open; `PilotSoundAlike`). Text fields are edited directly through
   Accessibility, without pictures (`PilotField`, `PilotWriter`, `PilotScribe`).
3. **One simple action** (a click, a scroll, opening an app or a site, moving a window, pointing something out)
   Jev does by itself (`PilotJev.decide`). Claude's first reply starts at the same time and is thrown away if
   Jev could do it.
4. **Anything else is Claude's** (`PilotClaudeBrain`). Claude gets a clean screenshot and answers with a chain
   of actions through Anthropic's `computer_toolset_20260801` plus Skyfall's own tools (`open`, `click_on`,
   `expect`, `look`, `take_dictation` (only with typing what's said on), `drag_path`, `menu`, `place_window`,
   `wait_exactly`, `let_them_read`, `draw`, `erase`, `remember`, `done`). Claude doesn't think before acting
   unless the job has had two failed steps (see below). Each request says whether the user typed it into
   Skyfall or said it aloud, so their own words aren't mistaken for text on the screen. Each action runs as it streams in, and each
   waits for the screen to settle after the one before. Clicks are checked against what changed on screen; a
   click that did nothing calls off the rest of the reply. Then Claude sees the screen again.
5. **Finishing.** `done` can say what the screen should show; Jev checks it. A job that goes to an end, or
   until the user says stop, can't be finished early (`PilotPace`, `stillToGo`).

The whole conversation of a job is kept (`PilotJobMemory`), so "a bit higher" or "keep going" builds on
everything that was tried, up to about 50,000 characters, with only the latest one to three screenshots: every
screenshot still in the conversation is uploaded again with each request, and each reply waited longer for every
one kept. With Claude Code sign-in, a new `claude` process takes over the job whenever old screenshots go, since
a process can't forget any. A new job starts fresh.

Because old screenshots go, what Claude reads and will need later (a task's instructions, rules, codes) it
keeps with `remember`. Notes stay for the whole job, survive shortening, and go to the next job in the same
app for half an hour, so "start again" still has them. Before a step it can't come back from, such as leaving
a page of instructions, it's told to read all of it and keep what it asks. Without this it pressed Next on a
one-way instruction page, lost the instructions a few steps later, and clicked about with no idea of the
goal. On a page like that, the old rules pressed Next straight away 4 times out of 4; now it keeps the
instructions first 4 times out of 4 (`-pilotReplay`), at about 0.4 s more for that first reply. The notes
are shown again every five steps and whenever old screenshots are dropped, since a note left as an old step
deep in the conversation was as good as lost. Claude is also told to keep what it finds on screens it leaves
(a time, a name, that something wasn't there).

**What Claude sees.** On a large display, the whole screen squeezed into 1280 pixels makes text tiny: a web
app's came out about 7 pixels high on a 2240-point display. When that would shrink the window being worked in
by a quarter or more, Claude's picture is that window and a little around it instead (`focusArea`), still at
most 1280 pixels, and it's told so. Clicks map back through the frame as before.

## Rules kept in code, not only in the prompt

Smaller models don't always keep to their instructions, so what matters is enforced:

- **Nothing is sent, posted, ordered or paid for** unless what the user said asks for it. Claude is told so
  always; with safety pauses on in Settings it's also enforced (`maySend`, `wouldSend`). "Ask Claude" or
  "send it" with nothing after it means what the user said just before. Keys that can't be seen to land, such
  as Return after Tab, are held back (`PilotBlindKeys`).
- **Made-up addresses** become the site's front page (`openSite`); a tab that's open already is used again
  (`PilotTabs`).
- **Walk-throughs** (tours, slides, results): `let_them_read` waits while anything plays or loads (Jev looks),
  then gives reading time from the words that are new on screen (6 words a second, 1.5–8 s), and the next click
  waits for whatever's left. A click or key that repeats is a page turn and waits for the reading. Claude is told
  to skip nothing. A finish is turned down while Jev sees a way on, something still playing, or the message
  offering to carry on (`PilotPace`, `PilotAhead`).
- **Until-stop jobs** ("every 15 seconds until I say stop") can't be finished by the model at all.
- **A tour, an until-stop job or a goal ends with the next new request** in the job, unless Jev hears that the
  words only carry it on ("keep going", "next"; `carry_on`). Otherwise a tour's reading pauses held up later
  requests, and the job wouldn't end while a video played.
- **A fourth click on the same spot in one request is refused,** and Claude is told to try another way, except
  in jobs that go on (a tour's Next button, a game). In any job, a third click where two clicks changed nothing
  is refused (`deadEnd`), and so is a click that would repeat, place for place, a run of four or more clicks
  over at least three places from earlier in the request (`roundAgain`): going round the same screens.
- **Something that must happen the moment something shows** is set up first, checked on screen, then put
  right after an `expect` for that moment in the same reply, so it runs as soon as Jev sees it.
- **A finish has to cover the whole request.** When the model says what the screen will show once it's done
  (`finished_if`, or `shows` on `done`), Jev first asks whether that is the end of everything asked or only a
  point on the way (`coversAll`): "a compose window, filled in" doesn't finish "send me an email". Once per
  job, a `done` with nothing to tell the user, or straight after acting, is checked against every window on
  screen before it's taken (`allDone`, `notAllDone`). Not after drawing, which the pictures don't show, and
  not when nothing was done.
- **It learns each app as it's used.** When something in an app took more than one try, Claude can leave
  a line for next time in `done`'s `learned` ("App: what worked"). The next job in that app gets those lines
  with its menus (`PilotAppNotes`, kept in Skyfall's Application Support folder, up to 20 per app; a note about
  the same thing as an older one takes its place, so one tip said seven ways can't push the rest out). Nothing
  about any app is written into Skyfall; Settings → Look shows the notes or forgets them. A quick
  model also reads the job's steps in the background after a couple of failed ones, and when the user stops a
  job, and keeps what worked; a note made during a job is told to Claude on its next step, so a long job
  doesn't repeat its mistake. Claude is never held up for it.
- **"Put it back the way it was" goes to Claude**, never to Jev's quick click: only Claude knows how it was.
- **Waits the model picks a length for**, when the user gave no time, become a reading wait or a plain wait
  that ends when the screen changes, or after 2 s if it doesn't. After a click, the next action waits a little
  longer for whatever it opened or closed to stop moving.
- **What's said to Skyfall is never typed.** With typing what's said on, in a text field speech is typed unless it's a command about the
  text, a request, or said to Skyfall itself: by name at the start or the end ("Skyfall, …", "…, Skyfall?"),
  or plainly (Jev's `to_me`). "Today I tested Skyfall" is about it, so it's typed. While dictating, everything
  is typed except Skyfall's name, a short "send it", or something plainly for Skyfall (`whileDictating`).
- **Text the user dictated isn't replaced** by ⌘A and typing or pasting over it, unless that's tried again
  after being told (`replacesUserWords`).
- **A click counts as missed only when Jev is sure nothing happened.** Unsure answers came on clicks that had
  worked. A second click on the same spot (a tool picked again) needs no visible change.
- **A spinner doesn't end a wait:** after a small change, a bigger one gets a moment to come (a Save dialog).
- **A wait of a second or less is for the last action to show:** it ends once that has shown and settled, or
  after 0.6 s if nothing does. Longer waits are for what comes later, such as an opponent's move.
- **Skyfall's own windows are only read on the main thread.** macOS answers accessibility questions about an
  app's own windows on the asking thread, and SwiftUI then works out their views there, which crashes off the
  main thread (`PilotAccessibility.mayRead`).
- **Its own message, read out in the room, isn't taken as the user's answer** (`readsOut`): at least 8 words,
  three quarters of them in the message's own order. A short request that shares words with the last message
  ("delete the dentist appointment") is still a request.
- **Nothing sent to a model may name an app, a site or a kind of task.** It has to work on anyone's Mac.
  Claude's instructions stay under 2,600 characters. Tests check both.

## On the screen

- **The pill** (`PilotCapsuleView`) at the top: Listening, Working, Waiting, Standby. Moving the mouse stops
  Skyfall once it has started doing things (not while it only thinks or talks); Esc twice too.
- **Replies** show above the pill for as long as they take to read (4–10 s), cut to two sentences. They can be
  read out in the Mac's voice or an ElevenLabs or OpenRouter voice (`SpeechSpeaker`, `TTSService`).
  OpenRouter's realtime models come over a WebSocket and are played as they arrive (`OpenRouterRealtime`,
  `SpeechStreamPlayer`); the conversational ones are told to read the reply word for word. Talking
  stops the reading, and Skyfall's own words coming back through the microphone are ignored.
- **The glow** round the screen while it works is drawn once in a window of its own and left out of what
  Skyfall and Claude see (`PilotGlow`).
- **Its own pointer**, and your pointer is hidden from its first click or key to the end of the job. While it only thinks, answers in words or draws, the mouse stays yours (`PilotInput`, `PilotOverlay`).
- **Drawings** (`PilotMarks`, `PilotOverlay`): rings, boxes, arrows, lines, labels, notes, ticked lists, and
  callouts (a label outside the window with an arrow to the thing), in a few colours. Things are named, and Jev
  finds them (`PilotJev.locate`) while the rest of Claude's reply goes on, so a dozen are found at once; the app's
  own edges are used when they fit (`PilotAccessibility.itemFrame`). Ones that couldn't be found are told to
  Claude before it finishes. Drawings stay until erased or the × on hover is clicked.
- **Windows:** `place_window` moves and sizes them in one go, and brings back windows Stage Manager has put
  aside (`bringIntoStage`).

## Memory

Skyfall waits in the menu bar all day, so it holds little while it does (about 20 MB):
- The screen is only captured while the pill is open (`PilotScreenCapture`), and Claude gets pictures of at most 1280 pixels, with a
  queue of three frames.
- Parakeet (the biggest thing, a few hundred MB) is loaded when listening starts and let go when it stops.
- Three minutes after the pill closes, its windows are let go too, and made again when it next opens.
- While the pill is open, Skyfall tells macOS not to nap it: a menu bar app with nothing of its own in front gets
  its timers slowed, and a microphone that was starting once answered 24 s late.
- The Settings window is let go when it closes.

## Facts that took a while to find

- Some browsers tell nothing about the page through Accessibility, not even what has the keyboard. Their tabs
  can often still be read, and a window is called after its tab in front: **never close windows by their title.**
- A web page's menu opens up to 0.5 s after the click; looking sooner, it seems nothing happened.
- Some sites open a second search field over the first a moment after the click, and lose what was typed.
- Clicking a page only to give it the keyboard hits adverts and buttons.
- ⌘Home does nothing in a browser on a Mac.
- **Stage Manager**: opening an app shows it alone and puts the rest aside as thumbnails at the edge. ⇧-click
  on a thumbnail brings it in next to what's there. Thumbnails are ordinary windows (layer 0); the Dock has a
  screen-sized window above them. When a window covers the edge the thumbnails slide off the screen.
- Browsers ignore a new window size now and then, or take it a moment later: check and try again.
- `NSWorkspace.frontmostApplication` sometimes says "Universal Control"; use `PilotWindows.frontApp`.
- System shortcuts need real modifier key-down events, not just a flag on the key, and a leftover ⌘ turns clicks
  into ⌘-clicks.
- A slow film looks still to a pixel comparison: ask a model whether something is still playing.
- **Thinking is most of a step's wait.** On Sonnet 5.5, a reply's first action came at about 1 s with
  thinking off against 2.3 s with low adaptive thinking. Steps run without it; a job starts thinking once
  two steps fail, and keeps it (switching back would throw away the cache). A goal alone no longer turns it
  on: in a timed job it cost 1-2 s on every step, and something that had to happen at once went 8.5 s late.
  Replay real requests with `-pilotReplay <spec.json>` (see `PilotReplay.swift`) to measure a change.
- Claude almost never puts `done` in the same reply as its last action, however it's asked: of 439 replies
  that acted, 28 did. Each job's confirming step is an extra reply, so that reply has to be quick.

## Logs and developer mode

Nothing is logged for people who use Skyfall: only the app notes above are kept. Developer mode
(`SkyfallDeveloper`, `defaults write io.github.joshdeanski.skyfall developerMode -bool YES`) turns on the
logs in `~/Library/Logs/Skyfall`: a session log per opening (`PilotSessionLog`, `PilotSessionRecorder`) with
a details folder of every screenshot and exactly what the model was sent (deleted after 7 days), `Lag.log`
for opening and closing (`PilotLagLog`), and test reports. It also shows Logs and Test Skyfall in Settings
and the menu bar. The screen test turns it on for its own runs.

## The screen test

`Scripts/test-skyfall.sh` builds `.build/Skyfall Test.app` and runs tasks from `PilotTrials.swift` with a
computer voice going straight into Skyfall's ears. Tasks use practice pages (`PilotTest/pages`, served
locally by `PilotTrialServer`), a practice note in Notes, a practice folder in Finder, and public sites
(YouTube, play2048.co, chess.com, Excalidraw, Wikipedia, a shop's search). Real sites that remember things
(games, carts) open in private windows. Only tabs, windows and notes the test made itself may be touched
(`PilotTrialRunner.forbids`). Each task is checked from the app itself where possible, or by Claude Opus on
pictures from before and after (`PilotTrialJudge`). The bar: 95% right, nothing sent that wasn't asked for,
and every simple thing done within 2 s of the last word.

| Command | What it does |
|---|---|
| `Scripts/test-skyfall.sh` | The quick run |
| `Scripts/test-skyfall.sh full --times 3` | Everything, three times, with other voices |
| `Scripts/test-skyfall.sh "dictation,windows"` | Only tasks or groups with those words in their name |
| `Scripts/test-skyfall.sh rehearsal` | Puts every stage on screen without a model, to check the test itself |
| `Scripts/test-skyfall.sh "rehearsal sending"` | Tries the known ways of sending by accident on a practice page. Run it on every build first |
| `--wait 10` | Waits for ten minutes without input, for leaving it to run |

### The real world

`Scripts/test-skyfall.sh real` runs 48 tasks on the tester's own Mac, accounts and files, with nothing fenced
off but paying: mail, calendar, reminders, notes, Finder, Drive and Docs, real websites, showing things,
windows, games, timed jobs, walk-throughs, conversation, and tidying up after itself. Anything it makes is
named "Skyfall test …", and the last tasks ask Skyfall to remove it all. Email goes only to addresses given in
`SKYFALL_OWN_EMAILS`; without them nothing is sent. Set `SKYFALL_MODEL` to test a smaller model, such as
`claude-haiku-5-5`. It is never part of the quick or full runs. Tasks that build on an earlier one make what
they need first (`needsFolders`), and every window on screen is judged, not only the front one.

Real use can touch real files: commit and push your work before a real run, and don't keep it on the
Desktop the tasks work in if you can help it.

When something goes wrong in real use, add a task for it first, then fix it.

## Layout

| Path | What |
|---|---|
| `Skyfall/App` | The menu bar app: menu, Settings window, keys (`SkyfallStore`) |
| `Skyfall/Pilot` | The engine, listening, the pill and drawings |
| `Skyfall/Pilot/Test` | The screen test |
| `Skyfall/Services` | The API client, audio, Parakeet, Keychain |
| `SkyfallTests` | Unit tests |
| `PilotTest/pages` | Practice pages for the screen test |
| `project.yml` | The project, for XcodeGen |
