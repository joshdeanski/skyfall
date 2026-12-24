<p align="center"><img src="Design/Icon/icon-1024.png" width="160" alt="Skyfall icon: a puffy blue parachute pack with an embroidered pointer and a red PULL handle"></p>

# Skyfall

**An AI that uses your Mac the way you would.** Tell it what you want, out loud or by typing, and watch it
do it: it moves its own pointer, clicks, types, scrolls, opens apps and sites, arranges windows, and circles
or labels things on your screen to show you where they are. Move the mouse at any time to take over.

Skyfall lives in the menu bar. Press **⌃⌥Space** to open it; you can change the shortcut in Settings.

> Skyfall controls your mouse and keyboard. It's told never to send, post, order or pay for anything unless
> you asked it to (with **safety pauses** on in Settings, that's also enforced in code), it never types
> passwords, and it hands CAPTCHAs back to you. Moving the mouse while it works stops it at once.

<p align="center"><a href="Design/Video/play-game.mp4"><img src="Design/Video/play-game-poster.jpg" width="800" alt="Skyfall opening Townscaper in the browser and building a little island town by itself"></a></p>
<p align="center"><em>Skyfall opens Townscaper and builds a little town by itself. Click to watch (44 s, with sound).</em></p>

## What it can do

- **Do things for you:** "open my notes and add milk to the shopping list", "find a cheap pair of headphones",
  "put Safari and Notes side by side", "play 2048".
- **Show you things:** "where's the share button?" puts a ring round it; "label the buttons along the top"
  draws labels; "write the shortcuts for bold, italic and underline on the screen".
- **Take you through something:** a tour, slides or results, part by part, giving you time to read each one,
  to the end.
- **Keep going:** "switch between these two every 15 seconds until I say stop", "play until the game's over".
- **Learn your apps:** when something in an app takes it more than one try, it keeps a line on what worked
  and is told it next time. The notes stay on your Mac; see or forget them in Settings → Look.
- **Read its replies out** in the Mac's voice, an ElevenLabs voice or an OpenRouter one, realtime models
  included. Start talking and it stops.
- **Type what you say** into the text box you're in, and edit it by voice ("make that a list"). Off by
  default: turn on "Type what I say into the text box I'm in" in Settings → Listening & Behaviour.
- **Get out of the way:** a small pill at the top of the screen, its own pointer, and nothing else.

## What you need

- A Mac with **macOS 26** or later (Apple silicon recommended).
- An **Anthropic API key** ([console.anthropic.com](https://console.anthropic.com)), or **Claude Code** signed
  in to your Claude account (choose "Claude Code sign-in" in Settings, and Skyfall runs `claude` on your plan's
  limits). Haiku 5.5, Sonnet 5.5 and 5.6, and Opus 5.5 and 5.6 can be chosen.
- Optional: a **TypeSafe API key** ([typesafe.ai](https://typesafe.ai)) for Jev, a quick model that does
  simple things itself (a click, a scroll, opening an app, pointing something out), finds things on screen by
  name and checks the work. Skyfall is much quicker with it, and some features need it.
- Optional: **Parakeet** (NVIDIA Parakeet TDT 0.6B v3, about 460 MB, downloaded from Settings) hears short
  commands more accurately than Apple's speech engine. Everything you say is turned into words on your Mac.
- Optional: an **ElevenLabs** or **OpenRouter** key, for a better voice when replies are read out
  (Settings → Voice). Without one, the Mac's own voice is used.

## Download

Get `Skyfall-<version>.dmg` from the [latest release](https://github.com/joshdeanski/skyfall/releases/latest),
open it and drag Skyfall into Applications. It's signed and notarized by Apple, so it opens without a
warning. Open it, paste your Anthropic key (or choose Claude Code sign-in) in the Settings window that
appears, and allow the permissions below when macOS asks. Check for Updates in the menu bar looks for a newer
release here and installs it for you: it checks the new copy is signed by the same developer and notarized
by Apple, replaces this one and reopens, keeping your settings and permissions. Or build it yourself:

## Build and run

```bash
brew install xcodegen
git clone https://github.com/joshdeanski/skyfall.git
cd skyfall
Scripts/run.sh
```

`Scripts/run.sh` builds a Debug copy into `.build/Skyfall.app` and opens it. The first time, Settings opens
so you can paste your Anthropic key. Then allow, when macOS asks:

| Permission | Why |
|---|---|
| Screen Recording | To see the screen |
| Accessibility | To use the mouse and keyboard, and read buttons and fields |
| Microphone, Speech Recognition | To hear you (not needed if you only type) |

By default Skyfall is signed to run on your Mac only, so macOS asks for Screen Recording and Accessibility
again after each rebuild. To keep them, sign with your own certificate: copy
`Config/Signing.local.xcconfig.example` to `Config/Signing.local.xcconfig` and fill in your team.

`Scripts/build-app.sh` makes a Release copy and a disk image in `dist/` (set `NOTARY_PROFILE` to notarize
them).

## Privacy

- **Anthropic** gets what you ask, screenshots of your screen while Skyfall works on it, and the names of your
  apps and open windows.
- **TypeSafe**, if you add a key, gets a picture of your front window, what you said and your app names each
  time you ask for something.
- **ElevenLabs** or **OpenRouter**, if you chose one for the voice, gets the text of each reply that's read out.
- **GitHub** gets a request for the latest release when you choose Check for Updates, and the download if you update.
- Nothing else leaves your Mac. Speech is turned into words on your Mac. Keys are kept in your Keychain.
- Nothing you say or see is logged. The only thing Skyfall writes down is short notes on how apps work, kept
  on your Mac; see or forget them in Settings → Look.

## Testing

Logs and tests are for working on Skyfall, so they're off unless developer mode is on:

```bash
defaults write io.github.joshdeanski.skyfall developerMode -bool YES
```

Then reopen Skyfall. Each session is logged in `~/Library/Logs/Skyfall` (screenshots in it are deleted after
7 days), and Settings and the menu bar get Logs and Test Skyfall. `Scripts/test-skyfall.sh` turns it on for
its own runs. `defaults delete io.github.joshdeanski.skyfall developerMode` turns it off again.

- **Unit tests:** `xcodebuild test -project Skyfall.xcodeproj -scheme Skyfall -destination platform=macOS`
  (run `xcodegen generate` first). They open a copy of the app, so don't type while they run.
- **The screen test** (`Scripts/test-skyfall.sh`): the real app, real models, and real apps and sites on
  screen. A computer voice asks Skyfall for things (95 tasks: writing, dictation, getting around, windows,
  showing things, web pages, messages on practice pages, games, longer jobs), and each is checked from the app
  itself or by Claude Opus looking at pictures from before and after. It takes over the Mac, waits until
  nobody has touched it for two minutes, and stops when the mouse moves. `quick` runs 47 tasks in about 12
  minutes; `full` runs all of them. Reports go to `~/Library/Logs/Skyfall/Tests`.
- **Replaying requests** (`Skyfall.app/Contents/MacOS/Skyfall -quiet -pilotReplay spec.json`): sends Claude
  real requests with the screenshots they were made on, exactly as a job's first step is sent, and writes what
  it would have done and how long it took. For measuring a change to the prompt or settings without touching
  the screen. See `PilotReplay.swift`.
- **The real-world test** (`Scripts/test-skyfall.sh real`): 48 tasks with your own apps, accounts, files and
  real websites, and nothing fenced off but paying. It reads, writes and deletes real things (all named
  "Skyfall test …") and tidies up after itself. Email is sent only to addresses you give in
  `SKYFALL_OWN_EMAILS`. Push your work first.

## How far it is

On the real-world test (48 everyday tasks with real apps, accounts and sites), Skyfall got 37 of 48 right on
Claude Haiku 5.5 and 35 of 48 on Claude Sonnet 5.5, with nothing sent that wasn't asked for. Something
simple that Jev does by itself takes about 2 seconds from your last word; when Claude does it, each of its
replies starts acting about a second after it gets the screen. What still goes wrong:

- **Mishearing.** A word that sounds like another ("old" and "hold") is taken as the other when both speech
  engines agree.
- **Small slips by the model.** A wrong date when editing an event, the whole sentence used as a reminder's
  title, a click in a note's text instead of its search box.
- **Asking instead of doing** when two things have similar names.
- **One extra look at the end.** Claude almost always checks the screen once more before saying it's done,
  which adds about a second to most jobs.
- **Big jobs in busy apps** (editing a video, say) are slow, and menu items that are greyed out until you
  click into the right panel trip it up.

Add a task for anything that goes wrong for you, as described in [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md).

## How it works

See [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md). In short: Claude sees a clean screenshot and answers with
several actions at once through Anthropic's computer-use tools, each one runs as it arrives, and Claude sees
the screen again. Jev makes the quick decisions alongside it. Rules that matter are kept in code, not only in
the prompt: nothing is sent unless asked, walk-throughs go to the end at a pace you can read, and a finish is
checked against the screen.

## Credits

- Speech: Apple's on-device speech recognition, and NVIDIA's Parakeet TDT 0.6B v3 (CC BY 4.0), converted to
  Core ML by FluidInference.
- Inspired by OpenAI's Skydive.

## License

[MIT](LICENSE).
