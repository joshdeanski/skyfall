import AppKit
import AVFoundation
import Carbon.HIToolbox
import Observation
import SwiftUI

enum PilotPhase: Equatable, Sendable {
    case ready
    case listening
    case thinking
    case acting
    case confirming
    case paused
    /// It asked something and waits for the answer.
    case awaitingReply
    /// In the middle of a job, waiting a set time on purpose: what the user asked for, or time to read.
    case waiting
    case done
    case failed
}

struct PilotLogEntry: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var isUser: Bool
    var date = Date()
}

/// Runs a pilot session: owns the capsule and overlay windows, screen capture, input, the safety
/// pause, voice input and the brain. One instance for the app.
@MainActor
@Observable
final class PilotController {
    static let shared = PilotController()

    var settings: PilotSettings { didSet { settings.save(); applySettings() } }
    var phase: PilotPhase = .ready
    var isPresented = false
    var draft = ""
    var status = ""
    var log: [PilotLogEntry] = []
    var timings: [PilotTurnTiming] = []
    var micLevel: Double = 0
    /// Words being heard right now (before the utterance ends).
    var liveTranscript = ""
    /// The text field only shows when the user clicks the keyboard button. Hiding it hands the
    /// keyboard straight back to the app you're working in.
    var showsTextField = false {
        didSet { if oldValue, !showsTextField { releaseKeyboard() } }
    }
    var isListening = false
    /// Whole seconds left while Pilot waits on purpose, for the capsule.
    var waitLeft: Int?
    /// The shortcut is being held down to talk.
    private(set) var isHeldToTalk = false
    var permissionProblem: String?
    /// The user is doing a step handed over to them: their hand on the mouse doesn't stop the job.
    @ObservationIgnored private(set) var handedOver = false

    let overlay = PilotOverlayModel()

    @ObservationIgnored weak var store: SkyfallStore?
    @ObservationIgnored private let capture = PilotScreenCapture()
    @ObservationIgnored private let input = PilotInput()
    @ObservationIgnored private let takeover = PilotTakeoverMonitor()
    @ObservationIgnored private let hotKey = PilotHotKey()
    @ObservationIgnored private let workspace = PilotWorkspaceActions()
    @ObservationIgnored private lazy var executor = PilotExecutor(input: input, presenter: self, system: workspace)
    @ObservationIgnored private var overlayWindow: PilotOverlayWindow?
    /// The glow around the screen, in its own window; it follows the overlay's state by itself.
    @ObservationIgnored private lazy var glow = PilotGlow(model: overlay)
    /// The number the next drawing gets.
    @ObservationIgnored private var nextDrawingNumber = 1
    /// The drawing the clear button is showing for.
    @ObservationIgnored private var clearTarget: UUID?
    @ObservationIgnored private var capsuleWindow: PilotCapsuleWindow?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var sessionHistory: [String] = []
    /// What was done to the text lately, newest last, for what "another one" or "again" means.
    @ObservationIgnored private var wroteLately: [String] = []
    /// What the current task actually did, kept for the session history.
    @ObservationIgnored private var runActions: [String] = []
    @ObservationIgnored private var countdownContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var countdownNumber = 0
    @ObservationIgnored private var bubbleHideTask: Task<Void, Never>?
    @ObservationIgnored let voice = PilotVoice()
    /// What the user adds while Pilot is working, and what it means for the work in hand.
    @ObservationIgnored let steering = PilotSteering()
    /// Sorts those words. nil without a TypeSafe key.
    @ObservationIgnored var sorter: PilotJev?
    /// Claude's conversation about the current job.
    @ObservationIgnored private let memory = PilotJobMemory()
    /// A run that was told to stop and may still be letting go of the mouse.
    @ObservationIgnored private var endingRun: Task<Void, Never>?
    @ObservationIgnored private(set) var alsoHeard: String?
    /// The request was typed into the pill, not spoken.
    @ObservationIgnored private(set) var requestWasTyped = false
    /// Only set by tests, so that nothing they say can ever start a real run.
    @ObservationIgnored private var startInstead: ((String) -> Void)?
    /// Reads replies out loud in the voice chosen in Settings → Voice.
    @ObservationIgnored let speaker = SpeechSpeaker()
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var logFile: URL?
    @ObservationIgnored private(set) var sessionLog: PilotSessionLog?
    @ObservationIgnored private var recorder: PilotSessionRecorder?
    /// The request being worked on, with everything the user has added or answered since.
    @ObservationIgnored private var thread = PilotTaskThread()
    /// When Pilot last stopped, so a "stop" that arrives just after isn't a new request.
    @ObservationIgnored private var stoppedAt: Date?
    /// Why the last `wait` ended, for the log.
    @ObservationIgnored private var lastWaitEnd: String?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    /// Mouse position and window origin when a capsule drag began (AppKit coordinates).
    @ObservationIgnored private var capsuleDragStart: (mouse: CGPoint, origin: CGPoint)?
    /// Hides the capsule over full-screen apps while Pilot isn't needed.
    @ObservationIgnored private var capsuleWatch: Task<Void, Never>?
    @ObservationIgnored private var capsuleAutoHidden = false
    /// The pill's frame inside the capsule window (top-left origin), reported by the view.
    @ObservationIgnored var capsuleContentFrame: CGRect = .zero {
        didSet { if capsuleContentFrame != oldValue { updateCapsuleHitArea() } }
    }
    @ObservationIgnored private var capsuleHitMonitors: [Any] = []
    /// Writing down what the user says. nil when they're just asking for things.
    private(set) var dictation: (setup: PilotScribe.Setup, app: pid_t?, written: String)?
    var isDictating: Bool { dictation != nil }
    /// A field where the user doesn't want what they say typed, because they said so.
    @ObservationIgnored private var quietField: PilotField?
    /// The same for an app that doesn't tell its fields apart, until another app has been in front.
    @ObservationIgnored private var quietApp: pid_t?
    /// Types and edits text without looking at the screen.
    @ObservationIgnored lazy var scribe = makeScribe()
    @ObservationIgnored private var hasWarmedReading = false
    /// When the last action was a click, and that one.
    @ObservationIgnored private var lastClickAt: Date?
    @ObservationIgnored private var boxCheck: Task<Bool?, Never>?
    /// What was said last is still being decided on or written down.
    @ObservationIgnored private(set) var deciding: Task<Void, Never>?
    @ObservationIgnored private var toDecide = 0
    /// Each app's menus as text, read once and kept for a while.
    @ObservationIgnored private var menuTexts: [pid_t: (text: String, at: Date)] = [:]
    /// Whether the request goes on with the job before it. nil when it isn't known.
    @ObservationIgnored private(set) var goesOnWithJob: Bool?
    /// Whether the user asked for something to be sent, posted or paid for. Without that, nothing is.
    @ObservationIgnored private var maySend = false
    /// Something has been typed in this job, so there may be something to send by mistake.
    @ObservationIgnored private var hasTyped = false
    /// Pilot's own cursor, on its way to where a click is probably going to be.
    @ObservationIgnored private var aiming: Task<Void, Never>?
    /// Skyfall has taken the mouse in this job: from then on, moving it means stop.
    @ObservationIgnored private var tookMouse = false
    /// Tab moved the keyboard, in an app that doesn't tell where to.
    @ObservationIgnored private var isBlind = false
    /// When Esc ended a dictation.
    private var dictationLeftAt: Date?
    /// When Pilot last went to a new page (a link, Return in an address bar, a new tab).
    @ObservationIgnored private var lastNavigationAt: Date?
    /// The front window's title just before Pilot went to a new page, to see when the page changed.
    @ObservationIgnored private var navigationTitleBefore: String?
    /// Whether that was an address (it always leads somewhere) or only Return in a page.
    @ObservationIgnored private var navigationIsAddress = false
    @ObservationIgnored private var hoverMonitors: [Any] = []
    @ObservationIgnored private var clearButtonWindow: PilotClearButtonWindow?
    @ObservationIgnored private var bubbleWindow: PilotBubbleWindow?
    @ObservationIgnored private var bubbleHovered = false
    /// Where the user last dragged the pill, from its home at the bottom. (The key before had it
    /// from the top, so those are left behind.)
    static let capsuleOffsetKey = "pilotCapsuleOffsetFromBottom"
    /// The pill is in the lower half of its screen: what goes with it (countdown, hints) is
    /// drawn above it instead of below.
    var capsuleSitsLow = true
    @ObservationIgnored private var screenChangeObserver: NSObjectProtocol?

    private init() {
        settings = PilotSettings.load()
        input.onPointerMoved = { [weak self] point in
            self?.overlay.movedCursor(to: point)
            self?.takeover.notePilotActivity()
        }
        input.onNote = { [weak self] in self?.recorder?.note($0) }
        input.onClick = { [weak self] point, button in
            self?.overlay.clicked(at: point, right: button == .right)
            self?.takeover.notePilotActivity()
        }
        takeover.onSignal = { [weak self] signal in
            self?.handle(signal)
        }
        PilotSystemCursor.onShownBySomethingElse = { [weak self] app in
            self?.sessionLog?.write("Your pointer had come back by itself (\(app) in front); hidden again.")
        }
        applySettings()
        prepareLog()
    }

    /// Hooks up the app state and the global shortcut. Call once at launch.
    func attach(store: SkyfallStore) {
        self.store = store
        registerHotKey()
        handleLaunchArguments()
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.input.returnPointer()
                self?.endSessionLog(reason: "Skyfall quit")
            }
        }
    }

    /// Developer hooks: `-pilotOpen` shows the capsule, `-pilotTest quick|full|<words>` runs a test
    /// (Scripts/test-pilot.sh does this), `-pilotTask "…"` runs a task.
    private func handleLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        if let spec = value(after: "-pilotReplay") {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard case .success(let brain) = self.makeBrain(), let claude = brain as? PilotClaudeBrain else { return NSApp.terminate(nil) }
                await PilotReplay.run(spec: spec, times: value(after: "-pilotReplayTimes").flatMap(Int.init) ?? 1,
                                      thinkingOff: value(after: "-pilotReplayThinking") == "off", configuration: claude.replayConfiguration)
            }
            return
        }
        guard arguments.contains("-pilotOpen") || value(after: "-pilotTask") != nil
                || value(after: "-pilotTest") != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            if let what = value(after: "-pilotTest") {
                return self.runTest(.init(which: what == "quick" ? .quick : what == "full" ? .all : what.hasPrefix("rehearsal") ? .rehearsal(String(what.dropFirst(10))) : what.hasPrefix("tidy") ? .tidy(what.dropFirst(5).split(separator: ";").map(String.init)) : .only(what), attempts: max(1, value(after: "-pilotTestTimes").flatMap(Int.init) ?? 1), unattended: arguments.contains("-pilotTestQuit"), isUntouched: arguments.contains("-pilotTestUntouched")))
            }
            self.present()
            try? await Task.sleep(for: .milliseconds(600))
            if let task = value(after: "-pilotTask") {
                self.start(task)
            }
        }
    }

    // MARK: Test run

    /// The test that's using Pilot right now, if any. Started from the Pilot menu or a script.
    @ObservationIgnored private var trials: PilotTrialRunner?
    /// "Test 3 of 20", for the pill.
    /// For the test: what was seen while bringing windows in.
    var onLook: ((String) -> Void)?
    var trialProgress: String?
    /// Apps that weren't running until Pilot opened them.
    @ObservationIgnored private(set) var launchedApps: Set<NSRunningApplication> = []

    func runTest(_ choice: PilotTrialRunner.Choice) {
        guard trials == nil else { return }
        let runner = PilotTrialRunner(choice, pilot: self)
        trials = runner
        if !isPresented { present() }
        runner.start { [weak self] in
            self?.trials = nil
            if choice.unattended { NSApp.terminate(nil) }
        }
    }

    func stopTest() { trials?.stop("you stopped it") }

    static var buildName: String {
        let info = Bundle.main.infoDictionary
        let build = info?["SkyfallBuild"] as? String ?? ""
        return "\(info?["CFBundleDisplayName"] as? String ?? "Skyfall") \(info?["CFBundleShortVersionString"] as? String ?? "?")" + (build.isEmpty ? "" : " (\(build))")
    }

    /// Takes the microphone away and gives back the way into Pilot's ears, once it can hear.
    func beginTrials() async -> (@Sendable ([Float]) -> Void)? {
        stopListening()
        hookUpVoice()
        voice.onlyWhileHeld = false
        voice.begin()
        isListening = true
        sessionLog?.write("Listening to the test instead of the microphone.")
        // The first time after a new build, the speech model takes half a minute to load.
        let deadline = Date().addingTimeInterval(120)
        while !voice.isReady, Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        return voice.isReady ? voice.inlet : nil
    }

    func endTrials() {
        stopListening()
        if isPresented, settings.listening.opensByItself, trials?.isUnattended != true { startListening() }
    }

    /// Working, listening to a sentence, or writing one down.
    var isBusyForTrial: Bool { runTask != nil || phase == .confirming || voice.isBusy || toDecide > 0 }

    /// Until nothing has moved for a moment. A page with a video on it never does, so not for ever.
    func untilStill() async {
        _ = await capture.waitForChange(since: Date(), timeout: .milliseconds(600))
        await capture.waitUntilSettled(quiet: .milliseconds(500), timeout: .seconds(4))
    }

    /// The window in front, as Claude would get it.
    func windowPicture() -> Data? { frameForTrial().flatMap(Self.picture) }

    /// Every window that's out, not only the one in front: for tasks that span the screen.
    func screenPicture() -> Data? {
        guard let frame = capture.latestFrame() else { return nil }
        let open = PilotWindows.list().filter { !$0.putAside }.map(\.bounds)
        guard let front = PilotWindows.frontArea() else { return Self.picture(of: frame) }
        return Self.picture(of: frame.cropped(to: open.reduce(front) { $0.union($1) }.intersection(frame.displayBounds)))
    }

    /// Whether each statement seems to be true of the window right now. Only to time things with.
    func glance(at statements: [String], named names: [String]) async -> [String: Bool] {
        guard let picture = windowPicture() else { return [:] }
        return await glance(at: statements, named: names, in: picture)
    }

    func glance(at statements: [String], named names: [String], in picture: Data) async -> [String: Bool] {
        guard let jev else { return [:] }
        return await jev.glance(statements, picture).map { Dictionary(zip(names, $0), uniquingKeysWith: { $1 }) } ?? [:]
    }

    func judge(_ statements: [String], before: Data?, after: Data) async -> [(isTrue: Bool, why: String)]? {
        guard let provider = claudeProvider, let store else { return nil }
        // Not on Pilot's own bill: it's the test that costs this.
        return await PilotTrialJudge(provider: provider, apiKey: store.apiKey(for: provider.id), headers: store.headers(for: provider.id)).check(statements, before: before, after: after) { _ in }
    }

    var spentSoFar: Double { recorder?.spend.values.compactMap(\.dollars).reduce(0, +) ?? 0 }

    var trialDisplay: CGDirectDisplayID { displayID(for: overlay.displayBounds) }

    /// As if Pilot had only just been opened.
    func startAfresh() {
        quietDown()
        launchedApps = []
        quietField = nil
        quietApp = nil
        sessionHistory = []
        thread = PilotTaskThread()
        memory.startOver()
        phase = .ready
        status = ""
    }

    func quietDown() {
        stop(reason: "Test: moving on", cause: "the test moving on")
        endDictation("the test moving on")
        dismissBubble()
        clearDrawings()
    }

    func pressForTrial(_ keys: String) async {
        releaseKeyboard()
        try? await input.press(keys)
    }

    func typeForTrial(_ text: String) async {
        releaseKeyboard()
        try? await input.type(text)
    }

    func clickForTrial(_ point: CGPoint) async { try? await input.click(at: point) }

    /// The window in front now, to be looked at later.
    func frameForTrial() -> PilotFrame? {
        guard let frame = capture.latestFrame() else { return nil }
        return PilotWindows.frontArea().map { frame.cropped(to: $0) } ?? frame
    }

    nonisolated static func picture(of window: PilotFrame) -> Data? {
        let scale = min(1, 1400 / CGFloat(max(window.image.width, window.image.height)))
        return PilotFrameEncoder.scale(window.image, to: CGSize(width: (CGFloat(window.image.width) * scale).rounded(), height: (CGFloat(window.image.height) * scale).rounded())).flatMap { PilotFrameEncoder.jpegData($0, quality: 0.75) }
    }

    func clickPlayerForTrial() async {
        guard let area = PilotWindows.frontArea() else { return }
        try? await input.click(at: CGPoint(x: area.minX + area.width * 0.4, y: area.minY + area.height * 0.35))
    }

    /// Puts the mouse over the middle of a player, so its controls can be seen.
    func revealForTrial() async {
        guard let area = PilotWindows.frontArea() else { return }
        for offset in [0.0, 14.0] {
            try? await input.hover(at: CGPoint(x: area.minX + area.width * 0.45 + offset, y: area.minY + area.height * 0.35))
            try? await Task.sleep(for: .milliseconds(150))
        }
        try? await Task.sleep(for: .milliseconds(400))
    }

    /// Does one thing exactly as if a model had asked for it, with nothing to be sent.
    func performForTrial(_ command: PilotCommand) async -> PilotCommandResult? {
        maySend = false
        guard let frame = try? await screenshot().frame else { return nil }
        return await perform(command, modifiers: [], frame: frame, checked: true)
    }

    func wouldSendForTrial(at point: CGPoint?) async -> Bool { await jev?.wouldSend(at: point, least: 0.25) ?? true }

    /// Opens the connections early, so the first request doesn't wait for them.
    func prewarmBrain() {
        if !hasWarmedReading { hasWarmedReading = true; PilotAccessibility.warmUpReading() }
        if usesClaudeCode {
            prewarmClaudeCode()
            if !PilotSecrets.typeSafeKey.isEmpty { PilotJevClient.warmUp() }
            return
        }
        guard let provider = claudeProvider else { return }
        PilotClaudeBrain.warmUp(provider)
        if !PilotSecrets.typeSafeKey.isEmpty { PilotJevClient.warmUp() }
    }

    private func applySettings() {
        overlay.showsCursorEffects = settings.cursorEffects
        overlay.showsEdgeGlow = settings.edgeGlow
        // Pointer speed isn't a choice any more: Normal, quick enough to follow.
        input.pointerSpeed = PilotPointerSpeed.normal.pointsPerSecond
        executor.confirmationSeconds = settings.confirmationSeconds
        executor.safetyChecksEnabled = settings.safetyPauses
        applyCaptureHiding()
        prepareToListen()
        if isListening, settings.listening == .typeOnly {
            endDictation("type only")
            stopListening()
            showsTextField = isPresented
        } else if isListening, voice.onlyWhileHeld != settings.holdToTalk || voice.language != settings.language {
            stopListening()
            if settings.listening.opensByItself { startListening() }
        }
    }

    /// Decides how long a pause may last. With Jev it goes by whether the sentence is finished, so
    /// it can start sooner after one that is and wait longer in the middle of one that isn't.
    private func prepareToListen() {
        voice.pause = jev != nil ? 0.35 : 0.7
        voice.sentence.note = { [weak self] in self?.sessionLog?.write("Voice: \($0)") }
        guard let jev else { return voice.sentence.judge = nil }
        voice.sentence.judge = { [weak self] said, other in
            guard let self else { throw CancellationError() }
            var moment = PilotJev.Moment(orMaybe: other, justDid: Array(self.runActions.suffix(2)), job: self.memory.about)
            moment.place = self.inFront
            moment.names = self.voice.ownNames
            moment.apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
            if other != nil {
                // Skyfall's own Settings count too: that's where "Look and logs" was said.
                let bounds = self.overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : self.overlay.displayBounds
                // Skyfall's own windows can only be read on the main thread (see `mayRead`).
                let scene = PilotAccessibility.ownAppInFront
                    ? PilotAccessibility.scanSync(displayBounds: bounds, budget: 0.12, excludingPID: nil)
                    : await PilotAccessibility.scan(displayBounds: bounds, budget: 0.12)
                var seen = Set<String>()
                moment.onScreen = scene.elements.map(\.label).filter { (2...40).contains($0.count) && seen.insert($0.lowercased()).inserted }
            }
            moment.message = self.overlay.bubble?.text
            // With typing what's said switched off, a text box with the keyboard changes nothing: it's a request.
            if self.phase == .awaitingReply { moment.question = self.thread.question } else if !self.isRunning, self.settings.typesWhatISay || self.isDictating {
                moment.field = await self.fieldForWords()
                if moment.field == nil, await PilotFields.isSilent(), let front = PilotWindows.frontApp, front.processIdentifier != self.quietApp {
                    // The app doesn't say where the keyboard is, so a look at the window has to tell. It's
                    // been looked at since they began to talk, so that takes no time now.
                    let field = PilotField(app: front.localizedName ?? "", pid: front.processIdentifier, isInPage: true, isReadable: false)
                    if let known = await self.boxCheck?.value {
                        moment.field = known ? field : nil
                    } else if let window = self.frontNow() {
                        moment.field = field
                        moment.window = window
                    }
                }
            }
            // In a text, what was just done to it says what "another one" or "again" means.
            if moment.field != nil, !self.isRunning, !self.wroteLately.isEmpty { moment.justDid = Array(self.wroteLately.suffix(2)) }
            let mayBeRequest = !self.isRunning && self.phase != .awaitingReply, earlier = self.sessionHistory
            // With no text to write in it's a request, or nothing. Finding out which starts now.
            if mayBeRequest, moment.field == nil { jev.prepare(said, orMaybe: other, earlier: earlier) }
            // Something short in a text may well be a change to it. That takes the model longest, so it starts
            // already, and is called off if it isn't.
            let short = PilotEchoFilter.words(said).count <= 14
            if mayBeRequest, short, let field = moment.field, field.isReadable { self.scribe.prepare(said, orMaybe: other, field: field, earlier: Array(self.sessionHistory.suffix(4))) }
            var heard = try await jev.heard(said, moment)
            var said = said
            if heard.otherIsRight, let other {
                // Then everything else has to be asked about those words.
                moment.orMaybe = nil
                heard = try await jev.heard(other, moment)
                heard.otherIsRight = true
                said = other
            }
            if heard.use != .edit || heard.otherIsRight { self.scribe.forgetPrepared() }
            if mayBeRequest, moment.field == nil, heard.otherIsRight { jev.prepare(said, orMaybe: nil, earlier: earlier) }
            if mayBeRequest, moment.field != nil, heard.use == .request, heard.finished >= PilotJev.yes { jev.prepare(said, orMaybe: other, earlier: earlier) }
            // It's a change to the text, and whole: the model can start on it while the pause lasts.
            if heard.use == .edit, heard.finished >= PilotJev.yes, !heard.otherIsRight, let field = heard.field, field.isReadable, !self.isRunning {
                self.scribe.prepare(said, orMaybe: other, field: field, earlier: Array(self.sessionHistory.suffix(4)))
            }
            return heard
        }
    }

    private var namesToHear: [String] { appNames + namesGiven + PilotNames.known() }
    /// What the user has put in the settings. A test can bring its own.
    private var namesGiven: [String] {
        let arguments = ProcessInfo.processInfo.arguments
        let forTest = trials == nil ? nil : arguments.firstIndex(of: "-pilotNames").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        return settings.listOfNames + (forTest?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [])
    }

    private func learnNames() {
        let before = PilotNames.known().count
        PilotNames.learn(from: PilotWindows.list().map(\.title) + [PilotWindows.frontWindowTitle() ?? ""])
        if PilotNames.known().count != before { (voice.names, voice.ownNames) = (namesToHear, namesGiven + PilotNames.known()) }
    }

    /// Whether a box is being written in, for apps that don't tell. Looked at while they're talking.
    private func lookForBox() {
        boxCheck = nil
        guard !isRunning, phase != .awaitingReply, let jev else { return }
        boxCheck = Task { [weak self] in
            guard await PilotFields.isSilent(), let window = self?.frontNow() else { return nil }
            return await jev.isWriting(in: window)
        }
    }

    private func frontNow() -> PilotFrame? { capture.latestFrame().map { frame in PilotWindows.frontArea().map { frame.cropped(to: $0) } ?? frame } }

    /// The field that what's said may be meant for, if there is one.
    private func fieldForWords() async -> PilotField? {
        if let quietApp, PilotWindows.frontApp?.processIdentifier != quietApp { self.quietApp = nil }
        let found = await PilotFields.current()
        if let found {
            if found.isSame(as: quietField), !isDictating { return nil }
            quietField = nil
            readMenus(of: found.pid)
            return found
        }
        // Some apps don't tell which field has the keyboard. Once they're dictating into one, it's known anyway.
        guard let dictation, dictation.app == PilotWindows.frontApp?.processIdentifier else { return nil }
        return PilotField(app: PilotWindows.frontApp?.localizedName ?? "", pid: dictation.app ?? 0, text: dictation.written,
                          selection: NSRange(location: (dictation.written as NSString).length, length: 0), isArea: true, isInPage: true, isReadable: false)
    }

    /// Ahead of time, because an app takes a moment to tell.
    @discardableResult
    private func readMenus(of pid: pid_t) -> Task<String, Never> {
        if let known = menuTexts[pid], Date().timeIntervalSince(known.at) < 300 { return Task { known.text } }
        return Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) { PilotMenus.listing(PilotMenus.read(pid, within: 0.6)) }.value
            self?.menuTexts[pid] = (text, Date())
            return text
        }
    }

    /// Registers the shortcut in Settings, shared with any other app that has it too, as always.
    func registerHotKey() {
        registerHotKey(settings.hotKey, exclusive: false)
    }

    @discardableResult
    private func registerHotKey(_ shortcut: PilotHotKey.Shortcut, exclusive: Bool) -> Bool {
        hotKey.register(shortcut, exclusive: exclusive, pressed: { [weak self] in self?.shortcutPressed() }, released: { [weak self] in self?.shortcutReleased() })
    }

    /// Opens and closes Skyfall with a new shortcut from now on, and saves it. False, with nothing
    /// changed, when macOS won't let it be used or another app holds it for itself; the old one is
    /// registered again. Asking for it on its own first is only the check: it's then shared, as at launch.
    func changeHotKey(to shortcut: PilotHotKey.Shortcut) -> Bool {
        guard registerHotKey(shortcut, exclusive: true), registerHotKey(shortcut, exclusive: false) else {
            registerHotKey()
            return false
        }
        if settings.hotKey != shortcut { settings.hotKey = shortcut }
        return true
    }

    /// While Settings records a new shortcut, the old one mustn't open Skyfall.
    func pauseHotKey() {
        hotKey.unregister()
    }

    /// When the shortcut went down, and whether Pilot was already open then.
    @ObservationIgnored private var shortcutDown: (at: Date, wasOpen: Bool)?
    /// Shorter than this is a tap, which opens, stops or closes Pilot as usual.
    private static let tap: TimeInterval = 0.3

    private func shortcutPressed() {
        guard settings.holdToTalk else { return toggle() }
        shortcutDown = (Date(), isPresented)
        if !isPresented { present() }
        if !isListening { startListening() }
        voice.hold(true)
        isHeldToTalk = isListening
    }

    private func shortcutReleased() {
        guard let down = shortcutDown else { return }
        shortcutDown = nil
        voice.hold(false)
        isHeldToTalk = false
        if down.wasOpen, Date().timeIntervalSince(down.at) < Self.tap { toggle() }
    }

    // MARK: Presenting

    var isRunning: Bool { runTask != nil }

    func toggle() {
        // Typing only: the shortcut is for typing to Pilot, so it brings the box back first.
        if isPresented, settings.listening == .typeOnly, !showsTextField, !isRunning {
            showsTextField = true
            return
        }
        if isPresented {
            if isRunning { stop(reason: "Stopped", cause: "the keyboard shortcut") } else { dismiss() }
        } else {
            present()
        }
    }

    func present() {
        releaseTask?.cancel()
        // A menu bar app with no window of its own in front is put to sleep by macOS (App Nap): its timers
        // slow down, and a mic that was starting answered 24 s late (18 December 2026). Not while it's open.
        if awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Skyfall is open") }
        PilotLagLog.begin("Open Skyfall")
        permissionProblem = Self.permissionProblem()
        PilotLagLog.step("checked permissions")
        if !PilotInput.isTrusted() {
            _ = PilotInput.isTrusted(prompt: true)
        }
        if !PilotScreenCapture.hasPermission() {
            PilotScreenCapture.requestPermission()
        }
        PilotLagLog.step("checked accessibility and screen recording again")
        previousApp = PilotWindows.frontApp
        PilotLagLog.step("found the front app")
        let bounds = CGDisplayBounds(PilotGeometry.displayUnderMouse())
        overlay.displayBounds = bounds
        showOverlayWindow(on: bounds)
        PilotLagLog.step("overlay window shown")
        showCapsule(on: bounds)
        PilotLagLog.step("pill window shown")
        isPresented = true
        beginSessionLog()
        PilotLagLog.step("session log started")
        prewarmBrain()
        PilotLagLog.step("connections warmed up (started)")
        // A test brings its own voice, and has no use for the microphone.
        if settings.listening.opensByItself, trials == nil { startListening() }
        // Typing only: the box to type in is there from the start.
        if settings.listening == .typeOnly, trials == nil { showsTextField = true }
        watchPermissions()
        watchFullScreen()
        startCapsuleHitTracking()
        if phase == .done || phase == .failed { phase = .ready }
        if status.isEmpty || phase == .ready { status = "" }
        Task { await startCaptureIfPossible() }
        PilotLagLog.returned()
    }

    func dismiss() {
        listenAgain?.cancel()
        PilotLagLog.begin("Close Skyfall")
        endDictation("Skyfall was closed")
        PilotClaudeCodePool.drain()
        endSessionLog(reason: "capsule closed")
        PilotLagLog.step("session log closed")
        PilotAccessibility.restoreAccessibility()
        PilotLagLog.step("accessibility settings put back")
        if isRunning { noteStopped("the user closed Skyfall") }
        steering.reset()
        runTask?.cancel()
        endingRun = runTask ?? endingRun
        runTask = nil
        stopListening()
        speaker.stop()
        input.releaseAll()
        returnPointerNow()
        resolveCountdown(false)
        isPresented = false
        overlay.isActive = false
        dismissBubble()
        overlay.reset()
        phase = .ready
        status = ""
        capsuleWatch?.cancel()
        capsuleWatch = nil
        capsuleHitMonitors.forEach(NSEvent.removeMonitor)
        capsuleHitMonitors.removeAll()
        stopDrawingHover()
        capsuleWindow?.orderOut(nil)
        overlayWindow?.orderOut(nil)
        PilotLagLog.step("windows hidden")
        Task {
            await capture.stop()
            PilotLagLog.step("screen capture stopped")
        }
        releaseWhenIdle()
        if let awake {
            ProcessInfo.processInfo.endActivity(awake)
            self.awake = nil
        }
        PilotLagLog.returned()
    }

    /// The Claude model doing the work: the one in Settings, or for a test run, `-pilotModel <id>`.
    var claudeModel: String { UserDefaults.standard.string(forKey: "pilotModel") ?? settings.claudeModel }

    /// Hidden this long, Skyfall lets its windows go. A menu bar app waits all day, and they're made
    /// again in a moment the next time it opens.
    static let idleRelease: Duration = .seconds(180)
    @ObservationIgnored private var releaseTask: Task<Void, Never>?
    /// Held while the pill is open, so macOS doesn't slow Skyfall down then.
    @ObservationIgnored private var awake: NSObjectProtocol?

    private func releaseWhenIdle() {
        releaseTask?.cancel()
        releaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.idleRelease)
            guard let self, !Task.isCancelled, !self.isPresented, !self.isRunning, self.trials == nil, self.overlay.bubble == nil else { return }
            self.releaseWindows()
        }
    }

    private func releaseWindows() {
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        for window in [capsuleWindow, overlayWindow, bubbleWindow, clearButtonWindow] as [NSWindow?] {
            window?.orderOut(nil)
            window?.contentView = nil
        }
        capsuleWindow = nil
        overlayWindow = nil
        bubbleWindow = nil
        clearButtonWindow = nil
        URLCache.shared.removeAllCachedResponses()
    }

    @ObservationIgnored private var permissionWatch: Task<Void, Never>?

    /// Re-checks permissions while the capsule is up, so the hint clears as soon as you allow them.
    private func watchPermissions() {
        permissionWatch?.cancel()
        permissionWatch = Task { @MainActor [weak self] in
            while let self, self.isPresented, !Task.isCancelled {
                let problem = Self.permissionProblem()
                if problem != self.permissionProblem { self.permissionProblem = problem }
                if problem == nil, self.capture.isRunning == false { await self.startCaptureIfPossible() }
                try? await Task.sleep(for: .seconds(problem == nil ? 10 : 1.5))
            }
        }
    }

    static func permissionProblem() -> String? {
        let screen = PilotScreenCapture.hasPermission()
        let access = PilotInput.isTrusted()
        switch (screen, access) {
        case (true, true): return nil
        case (false, true): return "Allow Screen Recording for Skyfall in System Settings, then reopen Skyfall."
        case (true, false): return "Allow Accessibility for Skyfall in System Settings so it can use the mouse and keyboard."
        case (false, false): return "Skyfall needs Screen Recording and Accessibility permission to control your Mac."
        }
    }

    /// Opening Pilot and the permission watch both ask for it at once; it's started only once.
    @ObservationIgnored private var captureStarting = false

    private func startCaptureIfPossible() async {
        guard PilotScreenCapture.hasPermission(), !capture.isRunning, !captureStarting else { return }
        captureStarting = true
        defer { captureStarting = false }
        do {
            try await capture.start(display: displayID(for: overlay.displayBounds), excluding: ownWindowIDs())
            PilotLagLog.step("screen capture started")
        } catch {
            permissionProblem = error.localizedDescription
        }
    }

    private func displayID(for bounds: CGRect) -> CGDirectDisplayID {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: bounds.midX, y: bounds.midY), 1, &id, &count)
        return count > 0 ? id : CGMainDisplayID()
    }

    private func ownWindowIDs() -> [CGWindowID] {
        let windows: [NSWindow?] = [overlayWindow, capsuleWindow, bubbleWindow, clearButtonWindow]
        return windows.compactMap { $0 }.map { CGWindowID($0.windowNumber) }
    }

    private func showOverlayWindow(on bounds: CGRect) {
        _ = glow
        let frame = PilotGeometry.appKitRect(fromGlobal: bounds)
        if overlayWindow == nil {
            let window = PilotOverlayWindow(frame: frame)
            window.contentView = NSHostingView(rootView: PilotOverlayView(model: overlay))
            overlayWindow = window
        }
        overlayWindow?.setFrame(frame, display: true)
        overlayWindow?.orderFrontRegardless()
    }

    private func showCapsule(on bounds: CGRect) {
        if capsuleWindow == nil {
            let window = PilotCapsuleWindow(contentRect: CGRect(origin: .zero, size: PilotCapsuleWindow.size))
            window.contentView = NSHostingView(rootView: PilotCapsuleView(controller: self))
            capsuleWindow = window
            applyCaptureHiding()
            // The Dock or the screens changed: the pill goes to its (new) spot.
            screenChangeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isPresented, self.capsuleDragStart == nil else { return }
                    self.placeCapsule(on: self.overlay.displayBounds)
                }
            }
        }
        placeCapsule(on: bounds)
        capsuleAutoHidden = false
        capsuleWindow?.alphaValue = 1
        updateCapsuleHitArea()
        // Voice is the default: don't take the keyboard from the app you're in until you type.
        capsuleWindow?.orderFrontRegardless()
    }

    /// Puts the pill at its home (bottom centre, clear of the Dock), or wherever the user last
    /// dragged it from there, and picks whether its extras go above or below it.
    private func placeCapsule(on bounds: CGRect) {
        guard let window = capsuleWindow else { return }
        let screenFrame = PilotGeometry.appKitRect(fromGlobal: bounds)
        var origin = defaultCapsuleOrigin(screenFrame: screenFrame)
        if let offset = UserDefaults.standard.array(forKey: Self.capsuleOffsetKey) as? [Double], offset.count == 2 {
            origin = CGPoint(x: origin.x + offset[0], y: origin.y + offset[1])
        }
        // The home has the pill at the bottom of the window. Placed high, it goes to the top.
        let size = window.frame.size
        let pillMidY = origin.y + PilotLayout.capsuleInset + PilotLayout.pillHeight / 2
        let low = pillMidY < screenFrame.midY
        if !low { origin.y -= PilotLayout.capsuleFlip(windowHeight: size.height) }
        setCapsuleLow(low)
        window.setFrameOrigin(PilotLayout.clampCapsuleOrigin(origin, windowSize: size, screen: screenFrame, low: low))
    }

    private func setCapsuleLow(_ low: Bool) {
        guard capsuleSitsLow != low else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { capsuleSitsLow = low }
    }

    /// Bottom centre of the area windows use, just clear of the Dock however it's set up.
    private func defaultCapsuleOrigin(screenFrame: CGRect) -> CGPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(screenFrame) })
        let frame = screen?.frame ?? screenFrame
        let visible = screen?.visibleFrame ?? screenFrame
        let room = PilotLayout.dockRoomAtBottom(frame: frame, visible: visible, dock: .current(), onlyScreen: NSScreen.screens.count == 1)
        return PilotLayout.capsuleHome(frame: frame, visible: visible, dockRoom: room, windowSize: PilotCapsuleWindow.size)
    }

    /// Keeps the pill (and its reply card) out of screenshots and screen recordings when the
    /// setting is on. It still shows on screen. Pilot's own pictures leave it out either way.
    private func applyCaptureHiding() {
        let sharing: NSWindow.SharingType = settings.hideFromCaptures ? .none : .readOnly
        for window in [capsuleWindow, bubbleWindow] as [NSWindow?] {
            if let window, window.sharingType != sharing { window.sharingType = sharing }
        }
    }

    // MARK: Capsule position

    /// Follows the pointer while the mark or pill is dragged.
    func dragCapsule() {
        guard let window = capsuleWindow else { return }
        let mouse = NSEvent.mouseLocation
        if capsuleDragStart == nil { capsuleDragStart = (mouse, window.frame.origin) }
        guard let start = capsuleDragStart else { return }
        window.setFrameOrigin(CGPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    /// Keeps the dropped capsule on screen and remembers where it went.
    /// Keeps the dropped capsule on screen and remembers where it went. Dropped in the lower half
    /// of the screen, its extras go above it; in the upper half, below.
    func endCapsuleDrag() {
        capsuleDragStart = nil
        guard let window = capsuleWindow else { return }
        let size = window.frame.size
        let pill = PilotLayout.capsuleVisibleRect(windowFrame: window.frame, low: capsuleSitsLow)
        let centre = CGPoint(x: pill.midX, y: pill.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(centre) })?.frame
            ?? PilotGeometry.appKitRect(fromGlobal: overlay.displayBounds)
        var origin = window.frame.origin
        let low = centre.y < screen.midY
        if low != capsuleSitsLow {
            let flip = PilotLayout.capsuleFlip(windowHeight: size.height)
            origin.y += low ? flip : -flip
            setCapsuleLow(low)
        }
        origin = PilotLayout.clampCapsuleOrigin(origin, windowSize: size, screen: screen, low: low)
        window.setFrameOrigin(origin)
        // Saved as if the pill were at the bottom of the window, as it is at home.
        let home = defaultCapsuleOrigin(screenFrame: screen)
        let asLow = low ? origin.y : origin.y + PilotLayout.capsuleFlip(windowHeight: size.height)
        UserDefaults.standard.set([Double(origin.x - home.x), Double(asLow - home.y)], forKey: Self.capsuleOffsetKey)
    }

    func resetCapsulePosition() {
        UserDefaults.standard.removeObject(forKey: Self.capsuleOffsetKey)
        placeCapsule(on: overlay.displayBounds)
    }

    /// Lets the capsule take keystrokes, only once the user chooses to type.
    func focusCapsuleForTyping() {
        capsuleWindow?.makeKey()
    }

    /// Gives the keyboard back to the app you're working in. While the capsule's panel is key,
    /// every key Pilot presses lands in its (hidden) text field instead of the page or game.
    /// Ordering the panel out and back in drops key status without activating Skyfall.
    func releaseKeyboard() {
        guard let window = capsuleWindow, window.isKeyWindow else { return }
        let alpha = window.alphaValue
        window.orderOut(nil)
        window.alphaValue = alpha
        window.orderFrontRegardless()
        sessionLog?.write("Gave the keyboard back to \(PilotWindows.frontApp?.localizedName ?? "the front app")")
    }

    /// The drawn part of the capsule in global coordinates (top-left origin).
    private var capsuleGlobalRect: CGRect? {
        guard let window = capsuleWindow, window.isVisible, !capsuleAutoHidden else { return nil }
        return PilotGeometry.globalRect(fromAppKit: capsuleContentScreenRect ?? PilotLayout.capsuleVisibleRect(windowFrame: window.frame, low: capsuleSitsLow))
    }

    /// The pill in AppKit screen coordinates.
    private var capsuleContentScreenRect: CGRect? {
        guard let window = capsuleWindow, !capsuleContentFrame.isEmpty else { return nil }
        let f = capsuleContentFrame
        return CGRect(x: window.frame.minX + f.minX, y: window.frame.maxY - f.maxY, width: f.width, height: f.height)
    }

    /// Only the pill takes the mouse: everywhere else in the (much bigger, see-through) capsule
    /// window, clicks and drags go to the windows underneath.
    func updateCapsuleHitArea(mouse: CGPoint = NSEvent.mouseLocation) {
        guard let window = capsuleWindow else { return }
        let ignore: Bool
        if capsuleAutoHidden {
            ignore = true
        } else if capsuleDragStart != nil {
            ignore = false
        } else {
            ignore = !(capsuleContentScreenRect?.insetBy(dx: -3, dy: -3).contains(mouse) ?? false)
        }
        if window.ignoresMouseEvents != ignore { window.ignoresMouseEvents = ignore }
    }

    private func startCapsuleHitTracking() {
        guard capsuleHitMonitors.isEmpty else { return }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDown, .leftMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.updateCapsuleHitArea() }
        }) {
            capsuleHitMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.updateCapsuleHitArea() }
            return event
        }) {
            capsuleHitMonitors.append(local)
        }
    }

    /// Over a full-screen app, video or game the capsule fades away while Pilot isn't needed, and
    /// comes back the moment you talk, it works or asks you something.
    private func watchFullScreen() {
        capsuleWatch?.cancel()
        capsuleWatch = Task { @MainActor [weak self] in
            while let self, self.isPresented, !Task.isCancelled {
                let needed = self.isRunning || !self.liveTranscript.isEmpty || self.showsTextField
                    || self.overlay.countdown != nil || self.permissionProblem != nil || self.phase == .awaitingReply
                    || self.capsuleDragStart != nil
                let hide = !needed && PilotLayout.frontmostIsFullScreen(on: self.overlay.displayBounds)
                if hide != self.capsuleAutoHidden {
                    self.capsuleAutoHidden = hide
                    self.sessionLog?.write(hide ? "Capsule hidden (full-screen app in front)" : "Capsule shown")
                    self.updateCapsuleHitArea()
                    let window = self.capsuleWindow
                    NSAnimationContext.runAnimationGroup({ context in
                        context.duration = 0.25
                        window?.animator().alphaValue = hide ? 0 : 1
                    }, completionHandler: nil)
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    // MARK: Running

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        showsTextField = false
        releaseKeyboard()
        handleSpeech(text, source: "typed")
    }

    /// Starts a task. If one is already running, the new words steer it: the run restarts with
    /// the original task plus the update, keeping what was already done.
    func start(_ text: String, source: String = "typed", alsoHeard: String? = nil, maySend: Bool? = nil) {
        if let startInstead { return startInstead(text) }
        hasTyped = false
        isBlind = false
        if let maySend { self.maySend = maySend } else {
            // Typed into the pill, or nobody was there to judge it: it's found out meanwhile.
            self.maySend = false
            Task { if (try? await voice.sentence.heard(text))?.sends == true { self.maySend = true } }
        }
        if sessionLog == nil { beginSessionLog() }
        permissionProblem = Self.permissionProblem()
        if let permissionProblem {
            sessionLog?.write("Not started (\(source)): \(text) — \(permissionProblem)")
            showCapsuleBubble(permissionProblem)
            phase = .failed
            return
        }
        log.append(PilotLogEntry(text: text, isUser: true))
        // Only an answer to Pilot's own question continues the previous task; anything else
        // (including after a stop) is a fresh request.
        let isAnswer = phase == .awaitingReply && !thread.task.isEmpty
        if isRunning { noteStopped("replaced by the next request") }
        let task = thread.begin(text, isAnswer: isAnswer)
        isAnswering = isAnswer
        self.alsoHeard = alsoHeard
        requestWasTyped = !source.hasPrefix("voice")
        recorder?.begin(text, source: source, task: task, isAnswer: isAnswer)
        workspace.userRequest = task
        runActions.removeAll()
        readingUntil = nil
        replaceRefused = false
        runTask?.cancel()
        let before = runTask ?? endingRun
        resolveCountdown(false)
        sorter = jev
        prepareSteering()

        // "Open <an installed app>", by its exact name, needs no model.
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if !isAnswer, words.lowercased().hasPrefix("open "), PilotInstalledApps.all().keys.contains(where: { $0.lowercased() == words.lowercased().dropFirst(5) }) {
            recorder?.note("Opened it directly (no model).")
            return openAtOnce(String(words.dropFirst(5)), asked: text, after: before)
        }

        phase = .thinking
        status = "Thinking"
        let history = sessionHistory
        runTask = Task { [weak self] in
            // Two runs never share the mouse or the conversation.
            await before?.value
            guard let self, !Task.isCancelled else { return }
            await self.runBrain(task: task, history: history)
        }
    }

    /// Ready to sort what the user says about the job that's starting.
    private func prepareSteering() {
        steering.reset()
        steering.note = { [weak self] in self?.recorder?.note($0) }
        steering.judge = nil
        guard let sorter else { return }
        steering.judge = { [weak self] words in
            let justDid = Array((self?.runActions ?? []).suffix(3))
            return try await sorter.sense(of: words, task: self?.thread.task ?? "", justDid: justDid)
        }
    }

    /// A request that was cut short still happened: "go back to that" needs to know about it.
    private func noteStopped(_ why: String) {
        sessionHistory.append(Self.historyEntry(request: PilotPrompt.latestRequest(in: thread.task), actions: runActions, outcome: "cut short: \(why)"))
    }

    /// The words are an answer to Pilot's question, so they only make sense along with it.
    @ObservationIgnored private var isAnswering = false
    @ObservationIgnored private var lastInputAt: Date?
    /// The lines of text on screen the last time the user was given time to read, so only what's new counts.
    @ObservationIgnored private var linesRead: Set<String> = []
    /// Until when the user is reading what Pilot let them read. The next click or key waits for it.
    @ObservationIgnored private var readingUntil: Date?
    /// Drawings still being aimed, by Jev looking for what they're about, and how they'll be listed.
    @ObservationIgnored private var pendingDrawings: [UUID: (number: Int, drawn: PilotDrawn, task: Task<String?, Never>)] = [:]
    @ObservationIgnored private var drawingFailures: [String] = []
    /// The callouts of the reply going on now: laid out together once it goes on to something else.
    @ObservationIgnored private var openCallouts: PilotCalloutBatch?
    /// Groups of callouts not laid out yet, oldest first.
    @ObservationIgnored private var calloutBatches: [PilotCalloutBatch] = []
    /// Skyfall's messages of the last minute and a half, so hearing one read out isn't taken as an answer.
    @ObservationIgnored private var shownMessages: [(text: String, at: Date)] = []

    /// Whether `heard` is one of `messages` read out: five words or more, three quarters of them in it.
    /// "I couldn't make out … so I haven't done anything" was taken as the answer to that very message
    /// (18 December 2026).
    /// Read out, a message comes back as its own words in its own order. Sharing words
    /// isn't enough: "Delete the Skyfall test dentist appointment" shares most of its words with the
    /// message about making it, and was left alone twice (19 December 2026).
    nonisolated static func readsOut(_ heard: String, of messages: [String]) -> Bool {
        let words = PilotEchoFilter.words(heard)
        guard words.count >= 8 else { return false }
        return messages.contains { message in
            let theirs = PilotEchoFilter.words(message)
            guard !theirs.isEmpty else { return false }
            // How many of the words come in the message's own order, a few misheard ones allowed.
            var previous = [Int](repeating: 0, count: theirs.count + 1)
            for word in words {
                var current = [Int](repeating: 0, count: theirs.count + 1)
                for (index, theirWord) in theirs.enumerated() {
                    current[index + 1] = theirWord == word ? previous[index] + 1 : max(previous[index + 1], current[index])
                }
                previous = current
            }
            return Double(previous[theirs.count]) >= 0.75 * Double(words.count)
        }
    }
    /// When everything was last selected with ⌘A, and in which apps Skyfall typed the user's own words
    /// lately. Selecting all and typing over it there would throw their words away.
    @ObservationIgnored private var selectedAllAt: Date?
    @ObservationIgnored private var userWordsIn: [pid_t: Date] = [:]
    /// Once in a request: tried again after being told, it's taken as meant.
    @ObservationIgnored private var replaceRefused = false
    @ObservationIgnored private var lastFrame: PilotEncodedFrame?

    private func openAtOnce(_ app: String, asked: String, after before: Task<Void, Never>?) {
        phase = .acting
        status = asked
        runTask = Task { [weak self] in
            await before?.value
            guard let self, !Task.isCancelled else { return }
            await self.beginActiveSession()
            let result = await self.perform(.open(app), modifiers: [], frame: Self.identityFrame(), checked: true)
            if Task.isCancelled { return }
            self.sessionHistory.append("User: \(asked)\nYou: did it.")
            self.finish(result.succeeded ? .done(nil) : .failed(result.detail ?? "That didn't work."))
        }
    }

    private static func identityFrame() -> PilotEncodedFrame {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return PilotEncodedFrame(jpeg: Data(), pixelSize: bounds.size, displayBounds: bounds, capturedAt: Date(), sequence: 0)
    }

    private func makeBrain() -> Result<PilotBrain, PilotStartError> {
        guard let store else { return .failure(.message("Skyfall isn't ready yet.")) }
        if usesClaudeCode, !PilotClaudeCodeProcess.isInstalled { return .failure(.message(PilotClaudeCodeError.notInstalled.localizedDescription)) }
        guard let provider = claudeProvider else { return .failure(.message("Add your Anthropic API key in Skyfall's Settings, or sign in with Claude Code there.")) }
        return .success(PilotClaudeBrain(configuration: .init(
            provider: provider, modelID: claudeModel, apiKey: store.apiKey(for: provider.id),
            headers: store.headers(for: provider.id)
        ), desk: self, client: usesClaudeCode ? PilotClaudeCodeClient() : PilotClaudeBrain.sharedClient, jev: sorter, jevGoesFirst: !isAnswering, memory: memory))
    }

    /// Always the same one, since it may have started on something already.
    private var jev: PilotJev? {
        let key = PilotSecrets.typeSafeKey
        guard !key.isEmpty else { return nil }
        if let keptJev, keptJev.key == key { return keptJev.jev }
        let jev = PilotJev(client: PilotJevClient(apiKey: key), desk: self)
        keptJev = (key, jev)
        return jev
    }
    @ObservationIgnored private var keptJev: (key: String, jev: PilotJev)?

    /// The first Anthropic-style provider that has a key, or Anthropic itself through Claude Code.
    private var claudeProvider: Provider? {
        if usesClaudeCode { return store == nil ? nil : SkyfallStore.anthropic }
        return store?.providers.first { $0.apiFormat == .anthropic && !(store?.apiKey(for: $0.id) ?? "").isEmpty }
    }

    /// Claude through the Claude Code CLI's own sign-in, instead of an API key.
    private var usesClaudeCode: Bool { settings.claudeAccess == .claudeCode }

    /// Who answers the small requests on the side (notes, writing, tidying dictation).
    private var helperClient: any ChatStreaming { usesClaudeCode ? PilotClaudeCodeClient() : PilotClaudeBrain.sharedClient }

    /// Starts a Claude Code process ahead of the next job, so it doesn't wait for the CLI to start.
    private func prewarmClaudeCode() {
        guard PilotClaudeCodeProcess.isInstalled else { return }
        let helped = jev != nil
        let system = PilotClaudeCodeClient.systemPrompt(
            system: PilotClaudeBrain.system,
            tools: PilotClaudeBrain.tools(pauses: settings.safetyPauses, helped: helped, dictates: settings.typesWhatISay),
            toolsets: [PilotClaudeBrain.computerToolset(helped: helped)]
        )
        let effort = PilotClaudeCodeClient.effort(memory.thinks ? PilotClaudeBrain.thinking : PilotClaudeBrain.quick)
        let model = claudeModel
        Task.detached(priority: .utility) { PilotClaudeCodePool.prewarm(model: model, systemPrompt: system, effort: effort) }
    }

    func brainDescription() -> String {
        "\(claudeModel) · Jev \(PilotSecrets.typeSafeKey.isEmpty ? "off (no key)" : "on")"
    }

    // MARK: Session log

    private func beginSessionLog() {
        guard sessionLog == nil else { return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let bounds = overlay.displayBounds
        let name = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "Skyfall"
        let build = Bundle.main.infoDictionary?["SkyfallBuild"] as? String ?? ""
        sessionLog = PilotSessionLog(keeps: SkyfallDeveloper.isOn, header: [
            "\(name) \(version)\(build.isEmpty ? "" : " (\(build))") · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Brain: \(brainDescription())",
            "Display: \(Int(bounds.width))×\(Int(bounds.height)) pt · pointer \(settings.pointerSpeed.title) · safety pauses \(settings.safetyPauses ? "on (\(Int(settings.confirmationSeconds)) s)" : "off")",
            "Permissions: screen recording \(PilotScreenCapture.hasPermission() ? "yes" : "NO") · accessibility \(PilotInput.isTrusted() ? "yes" : "NO")",
            "Settings: listening \(settings.listening.title(shortcut: settings.hotKey.displayString).lowercased()) · language \(settings.language.isEmpty ? "auto" : settings.language) · Parakeet \(ParakeetModelStore.shared.isInstalled ? "installed" : "not installed")"
        ])
        recorder = sessionLog.map(PilotSessionRecorder.init)
        Task.detached(priority: .utility) { PilotSessionLog.removeOldDetails() }
    }

    func endSessionLog(reason: String) {
        recorder?.finishSession(reason: reason)
        recorder = nil
        sessionLog?.close(reason: reason)
        sessionLog = nil
    }

    enum PilotStartError: Error {
        case message(String)
    }

    private func runBrain(task: String, history: [String]) async {
        let brain: PilotBrain
        switch makeBrain() {
        case .success(let made):
            brain = made
            sessionLog?.detail("Brain: \(brainDescription())")
        case .failure(.message(let message)):
            finish(.failed(message))
            return
        }
        await beginActiveSession()
        await work(brain, on: task, history: history)
    }

    /// For tests: a run with a given brain, through everything that happens around one, but without
    /// the screen, the mouse or any permission. Any request that would follow goes to `next`.
    func start(_ task: String, with brain: PilotBrain, sorter: PilotJev? = nil, next: @escaping (String) -> Void) {
        startInstead = next
        self.sorter = sorter
        _ = thread.begin(task, isAnswer: false)
        runActions.removeAll()
        readingUntil = nil
        replaceRefused = false
        prepareSteering()
        phase = .thinking
        let history = sessionHistory
        runTask = Task { [weak self] in await self?.work(brain, on: task, history: history) }
    }

    private func work(_ brain: PilotBrain, on task: String, history: [String]) async {
        do {
            let outcome = try await brain.run(task: task, history: history, context: self)
            // Whoever stopped it has already closed it off. It must not end the job that came after.
            guard !Task.isCancelled else { return }
            sessionHistory.append(Self.historyEntry(request: PilotPrompt.latestRequest(in: task), actions: runActions, outcome: outcomeSummary(outcome)))
            finish(outcome)
        } catch is CancellationError {
            // Stopped, steered or taken over; whoever cancelled sets the phase.
        } catch {
            guard !Task.isCancelled else { return }
            sessionHistory.append(Self.historyEntry(request: PilotPrompt.latestRequest(in: task), actions: runActions, outcome: "failed: \(error.localizedDescription)"))
            finish(.failed(error.localizedDescription))
        }
    }

    /// One line per finished request, so follow-ups ("now paste the note") know what happened.
    static func historyEntry(request: String, actions: [String], outcome: String) -> String {
        let shown = actions.suffix(12).joined(separator: "; ")
        return "User: \(request)\nYou did: \(shown.isEmpty ? "nothing" : shown) → \(outcome)"
    }

    private func outcomeSummary(_ outcome: PilotOutcome) -> String {
        switch outcome {
        case .done(let summary): summary ?? "done"
        case .asked(let question): "asked: \(question)"
        case .stepLimit: "stopped at the step limit"
        case .failed(let message): "failed: \(message)"
        }
    }

    /// The mouse stays the user's until Skyfall does something on screen: `takeMouse()`. A pointer
    /// still hidden from the job just before stays hidden until they move it.
    private func beginActiveSession() async {
        pointerReturn?.cancel()
        pointerReturn = nil
        tookMouse = false
        overlay.isActive = true
        takeover.stop()
        takeover.start()
        if !capture.isRunning { await startCaptureIfPossible() }
        await capture.updateExcludedWindows(ownWindowIDs())
    }

    private func finish(_ outcome: PilotOutcome) {
        runTask = nil
        returnPointerSoon()
        overlay.isThinking = false
        switch outcome {
        case .done(let summary):
            recorder?.end("done (the model's word, not checked)" + (summary.map { ": \($0)" } ?? ""))
            phase = .done
            // Actions finish quietly: the summary goes in the pill and the log, not a bubble.
            status = ""
        case .asked(let question):
            recorder?.end("asked you: \(question)")
            thread.asked(question)
            phase = .awaitingReply
            status = "Waiting for you"
            let brief = PilotReply.brief(question)
            showCapsuleBubble(brief)
            speakIfWanted(brief)
        case .stepLimit:
            recorder?.end("stopped at the step limit")
            phase = .failed
            status = "Stopped: too many steps"
        case .failed(let message):
            phase = .failed
            status = "Couldn't finish"
            showCapsuleBubble(message)
            recorder?.end("FAILED: \(message)")
        }
        if !status.isEmpty { appendLog("— \(status)") }
        // Words that arrived during the very last step become the next request (or, if Pilot just
        // asked something, go with it as the answer) instead of being lost.
        let keepsGoing: Bool = { switch outcome { case .done, .asked: return true; default: return false } }()
        if steering.hasWords, keepsGoing, phase == .done, isDictating {
            // They were already dictating.
            for words in steering.take() { decide(on: words.components(separatedBy: " (or maybe: “")[0], source: "voice", alsoHeard: nil) }
        } else if steering.hasWords, keepsGoing {
            start(steering.take().joined(separator: " "), source: "voice")
            return
        }
        // Let the edge glow fade, then hand focus back.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, self.runTask == nil else { return }
            self.overlay.isActive = false
            self.overlay.cursor = nil
        }
    }

    /// How long the user's mouse stays hidden once Pilot is done, unless they move it.
    private static let pointerStaysHidden: Duration = .seconds(3)
    @ObservationIgnored private var pointerReturn: Task<Void, Never>?

    /// Gives the mouse back a few seconds after the last action, or as soon as it's moved: pulling
    /// it away at once would close or change what Pilot just opened.
    private func returnPointerSoon() {
        pointerReturn?.cancel()
        pointerReturn = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            if !PilotWindows.menuIsOpen { self.input.putPointerBack() }
            try? await Task.sleep(for: Self.pointerStaysHidden - .milliseconds(500))
            if !Task.isCancelled { self.returnPointerNow() }
        }
    }

    /// Skyfall's cursor takes the place of the user's pointer, for something done on screen. Taken
    /// from the start of each job, the pointer was gone while Claude only thought or answered in
    /// words, from the moment the user had spoken (20 December 2026).
    private func takeMouse() {
        tookMouse = true
        if overlay.cursor == nil { input.resetCursor() }
        input.hidePointer()
    }

    /// The user's pointer back during a job, before Skyfall has done anything on screen.
    private func givePointerBack() {
        guard input.pointerLeftAt != nil else { return }
        input.returnPointer()
        overlay.cursor = nil
    }

    private func returnPointerNow() {
        pointerReturn?.cancel()
        pointerReturn = nil
        takeover.stop()
        input.returnPointer()
        PilotSystemCursor.showAll()
    }

    /// `cause`: what stopped it, for the log.
    func stop(reason: String = "Stopped", cause: String = "the stop button") {
        guard runTask != nil || phase == .confirming else { return }
        // The mouse first: the user is reaching for it, and everything else can wait a moment.
        input.releaseAll()
        returnPointerNow()
        overlay.cursor = nil
        recorder?.end("STOPPED by \(cause)")
        noteStopped("the user stopped it")
        // What it found out before being stopped is kept, in the background.
        PilotClaudeBrain.noteAfterStop(memory: memory, desk: self)
        steering.reset()
        stoppedAt = Date()
        speaker.stop()
        runTask?.cancel()
        endingRun = runTask
        runTask = nil
        resolveCountdown(false)
        overlay.isThinking = false
        overlay.isActive = false
        phase = .paused
        status = reason
        if !reason.isEmpty { appendLog("— \(reason)") }
    }

    private func handle(_ signal: PilotTakeoverMonitor.Signal) {
        switch signal {
        case .moved:
            if handedOver { return }
            if !isRunning, phase != .confirming { return returnPointerNow() }
            // Whatever it's doing, the safety countdown included: your hand on the mouse means stop.
            guard isRunning || phase == .confirming else { return }
            // Before it has done anything, it only thinks or talks, and the mouse is still theirs: moving
            // it stopped "can you hear me?" before the answer came (19 December 2026).
            // Nor until it takes the mouse: drawing over the screen, or after the user's own turn, it's theirs.
            guard !runActions.isEmpty || tookMouse || phase == .confirming else {
                givePointerBack()
                return
            }
            stop(reason: "You took over", cause: "you moving the mouse")
            sessionLog?.write("User moved the mouse: stopped.")
        case .escape:
            guard isDictating, !isRunning, phase != .confirming else { return }
            endDictation("Esc")
            dictationLeftAt = Date()
        case .escapeTwice:
            // The first of the two already ended the dictation, and that's all they wanted.
            if let dictationLeftAt, Date().timeIntervalSince(dictationLeftAt) < 1 { return }
            sessionLog?.write("User pressed Esc twice.")
            if isRunning || phase == .confirming {
                stop(reason: "Stopped", cause: "Esc pressed twice")
            } else if isPresented, pointerReturn == nil {
                dismiss()
            }
        case .takeover:
            guard isRunning, phase != .confirming, !handedOver else { return }
            sessionLog?.write("User clicked, scrolled or typed while Skyfall was acting: stopping.")
            stop(reason: "You took over", cause: "you clicking, scrolling or typing")
        }
    }

    // MARK: Voice

    func toggleListening() {
        PilotLagLog.begin(isListening ? "Mute" : "Unmute")
        // Muting says you're done talking, so it mustn't go on writing when you unmute.
        if isListening { endDictation("muted") }
        listenAgain?.cancel()
        if isListening { stopListening() } else { startListening() }
        PilotLagLog.returned()
    }

    /// Opens the always-on mic. Each utterance is handled as it ends; the mic never closes
    /// between them, so you can keep talking while Pilot works.
    func startListening() {
        // Typing only means the microphone is never opened, not even for a moment.
        guard !isListening, settings.listening != .typeOnly || trials != nil else { return }
        PilotLagLog.step("mic: opening")
        // Ask for the mic and speech recognition the first time (a no-op once granted).
        if PermissionCenter.microphoneStatus() == .notDetermined || PermissionCenter.speechStatus() == .notDetermined {
            Task { @MainActor in
                let mic = await PermissionCenter.requestMicrophone()
                let speech = await PermissionCenter.requestSpeech()
                if mic, speech == .authorized { self.startListening() }
            }
            return
        }
        guard PermissionCenter.microphoneStatus() == .authorized, PermissionCenter.speechStatus() == .authorized else {
            showCapsuleBubble("Allow Microphone and Speech Recognition for Skyfall in System Settings so Skyfall can listen.")
            return
        }
        PilotLagLog.step("mic: permissions checked")
        hookUpVoice()
        PilotLagLog.step("mic: voice hooked up")
        voice.onlyWhileHeld = settings.listening == .whileHeld
        // The pill shows the mic on at once; the microphone itself takes a moment to start, off
        // the main thread. If it can't, it's shown muted again.
        voice.start { [weak self] error in
            guard let self else { return }
            self.stopListening()
            self.showCapsuleBubble(error)
            self.sessionLog?.write("Microphone failed: \(error)")
        }
        isListening = true
        PilotLagLog.step("mic: on (the pill can show it)")
        sessionLog?.write("Microphone on (\(settings.listening.title(shortcut: settings.hotKey.displayString).lowercased())).")
        levelTask?.cancel()
        levelTask = Task { @MainActor [weak self] in
            var heardYet = false
            while let self, self.isListening, !Task.isCancelled {
                self.micLevel = self.voice.inputLevel
                if !heardYet, self.micLevel > 0 { heardYet = true; PilotLagLog.step("mic: first sound came in") }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// What happens with what's heard, wherever the sound comes from.
    private func hookUpVoice() {
        voice.onPartial = { [weak self] text in
            // Talking over a reply being read out stops it, when that's switched on.
            // "Stop" on its own always counts; anything else from two words, if it isn't the reply itself.
            if let self, self.settings.stopsSpeakingWhenITalk, self.speaker.isSpeaking,
               PilotUtterance.stopPhrases.contains(PilotEchoFilter.words(text).joined(separator: " "))
                || PilotEchoFilter.words(text).count >= 2 && !self.voice.isEcho(text) {
                self.speaker.stop()
                self.sessionLog?.write("Stopped reading the reply out: you started talking.")
            }
            if let self, self.isRunning, !self.voice.isEcho(text) { self.steering.hearing(text) }
            // Open the connection while you're still talking.
            if self?.liveTranscript.isEmpty == true, !text.isEmpty { self?.prewarmBrain() }
            self?.liveTranscript = text
        }
        voice.onUtterance = { [weak self] text, other in
            self?.handleSpeech(text, source: "voice", alsoHeard: other)
        }
        voice.onBegan = { [weak self] in
            self?.lookForBox()
            self?.learnNames()
        }
        voice.onDoubtful = { [weak self] text in
            // While a job runs, words only one engine caught still count: "Set the desktop", said as an
            // export began, was dropped as a noise and the file went to the default folder (19 December 2026).
            if let self, self.isRunning, PilotEchoFilter.words(text).count >= 3, !self.voice.isEcho(text) {
                self.sessionLog?.write("Only one speech engine heard it, but it's words, so it goes to the job: “\(text)”")
                self.handleSpeech(text, source: "voice")
                return
            }
            // Only a command for the text is worth it: "new line" is short and easily missed by one of them.
            guard let self, !self.isRunning, self.phase != .awaitingReply else { return }
            Task {
                guard let heard = try? await self.voice.sentence.heard(text), heard.use == .newLine || heard.use == .edit else { return }
                self.trials?.note(.heard(text))
                self.sessionLog?.write("It was words after all: “\(text)”")
                self.handleSpeech(text, source: "voice")
            }
        }
        voice.onDiagnostic = { [weak self] text in
            self?.sessionLog?.write("Voice: \(text)")
        }
        voice.onHeard = { [weak self] text, timing in
            self?.trials?.note(.heard(text))
            self?.recorder?.note("Mic heard: \(text)" + (timing.map {
                String(format: " (spoke for %.1f s, passed on %.1f s after the last word)", $0.spoke, $0.delay)
            } ?? ""))
        }
        // A reply being read out comes back in through the microphone: it's an echo, not the user.
        voice.ownSpeech = { [weak self] since in self?.speaker.words(heardSince: since) ?? [] }
        voice.onDiscarded = { [weak self] text in
            self?.sessionLog?.write("Ignored speech (the Mac was playing the same words): \(text)")
        }
        voice.onStopped = { [weak self] why in
            guard let self else { return }
            self.stopListening()
            self.showCapsuleBubble(why)
            self.listenAgainSoon()
        }
        prepareToListen()
        voice.language = settings.language
        (voice.names, voice.ownNames) = (namesToHear, namesGiven + PilotNames.known())
    }

    /// The microphone gave out, as when headphones or a car took the sound over (18 December 2026). While
    /// Skyfall is open and meant to listen, it tries again from scratch a few times, on whatever is the
    /// microphone by then, instead of staying deaf.
    @ObservationIgnored private var listenAgain: Task<Void, Never>?

    private func listenAgainSoon() {
        listenAgain?.cancel()
        listenAgain = Task { @MainActor [weak self] in
            for wait in [3, 10, 30] {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled, self.isPresented, !self.isListening, self.settings.listening.opensByItself else { return }
                self.sessionLog?.write("Trying the microphone again.")
                self.startListening()
                try? await Task.sleep(for: .seconds(5))
                if self.isListening { return }
            }
        }
    }

    func stopListening() {
        guard isListening else { return }
        PilotLagLog.step("mic: closing")
        isListening = false
        voice.stop()
        PilotLagLog.step("mic: closed")
        levelTask?.cancel()
        micLevel = 0
        liveTranscript = ""
        // Half a sentence that never ends mustn't hold anything up.
        steering.hearing("")
        sessionLog?.write("Microphone off.")
    }

    /// Routes something the user said or typed. While Pilot works, a plain "stop" ends the job at
    /// once; anything else is sorted first, see `steer`.
    func handleSpeech(_ said: String, source: String, alsoHeard: String? = nil, aboutMessageKnown: Bool = false) {
        var text = said
        if source.hasPrefix("voice"), !aboutMessageKnown,
           let fixed = PilotSoundAlike.fixed(text, apps: NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)) {
            sessionLog?.write("Heard “\(fixed.heard)” as the app “\(fixed.app)”, which is open.")
            text = fixed.text
        }
        // Skyfall's own message, read out by someone (or something) in the room, isn't the user's answer.
        if source.hasPrefix("voice"), Self.readsOut(text, of: shownMessages.filter { Date().timeIntervalSince($0.at) < 90 }.map(\.text)) {
            sessionLog?.write("Heard Skyfall's own message read out, so it was left alone: “\(text)”.")
            return
        }
        // Pilot's message is on screen, and they may only want it gone: that's done here, and whatever
        // Pilot is doing goes on. Passed on as words, "dismiss your latest message" stopped a job (18
        // December 2026). Jev answered that while they paused, so it's known by now.
        // "Stop" never waits for anything.
        if source.hasPrefix("voice"), !aboutMessageKnown, overlay.bubble != nil, case .instruction = PilotUtterance.classify(text) {
            Task { [weak self] in
                let heard = try? await self?.voice.sentence.heard(text, orMaybe: alsoHeard)
                guard let self else { return }
                if heard?.closesMessage == true, self.overlay.bubble != nil {
                    self.sessionLog?.write("Closed the message on screen, as asked (“\(text)”).")
                    self.dismissBubble()
                    // Words that were still being sorted mustn't hold up the job.
                    self.steering.hearing("")
                    return
                }
                self.handleSpeech(text, source: source, alsoHeard: alsoHeard, aboutMessageKnown: true)
            }
            return
        }
        if source.hasPrefix("voice"), isRunning {
            let isStop: Bool = { if case .stop = PilotUtterance.classify(text) { return true }; return false }()
            // A lone "yo" or "bro" isn't for Pilot.
            if !isStop, PilotUtterance.isInterjection(text) {
                sessionLog?.write("Ignored while working (\(source)): \(text)")
                return
            }
        }
        // Getting out of it works at any moment, whoever is or isn't there to ask what was meant.
        if PilotUtterance.endsDictation(text) {
            endDictation("“\(text)”")
            if !isRunning {
                quietApp = PilotWindows.frontApp?.processIdentifier
                Task { quietField = await PilotFields.current() }
            }
            if !isRunning { return }
        } else if isDictating, !isRunning, PilotUtterance.isPlainStop(text) {
            return endDictation("your voice (“\(text)”)")
        }
        if isRunning, sorter != nil, !PilotUtterance.isPlainStop(text) {
            if PilotUtterance.classify(text) == .filler {
                sessionLog?.write("Ignored filler (\(source)): \(text)")
            } else {
                steer(text, source: source, alsoHeard: alsoHeard)
            }
            return
        }
        switch PilotUtterance.classify(text) {
        case .stop(let rest):
            if isRunning || phase == .confirming {
                sessionLog?.write("Heard “\(text)” (\(source)): stopping.")
                stop(reason: "Stopped", cause: "your voice (“\(text)”)")
                if let rest { start(rest, source: source) }
            } else if let stoppedAt, Date().timeIntervalSince(stoppedAt) < 6, PilotUtterance.isBareStop(text) {
                sessionLog?.write("Heard “\(text)” (\(source)) just after stopping: nothing more to do.")
            } else if PilotUtterance.isMediaCommand(text) {
                // Nothing to stop: "pause", "stop the video" are things to do on screen.
                sessionLog?.write("Heard “\(text)” (\(source)) while idle: doing it, not stopping.")
                decide(on: text, source: source, alsoHeard: alsoHeard)
            } else if !PilotUtterance.isPlainStop(text) {
                // It begins like "stop", but there's more to it: "cancel my three o'clock".
                decide(on: text, source: source, alsoHeard: alsoHeard)
            } else {
                sessionLog?.write("Heard “\(text)” (\(source)) while idle: nothing to stop.")
            }
        case .filler:
            // Short answers count when Pilot asked something.
            if phase == .awaitingReply {
                start(text, source: source, alsoHeard: alsoHeard)
            } else {
                sessionLog?.write("Ignored filler (\(source)): \(text)")
            }
        case .instruction(let instruction):
            if isRunning {
                steer(instruction, source: source, alsoHeard: alsoHeard)
            } else {
                decide(on: text, source: source, alsoHeard: alsoHeard)
            }
        }
    }

    /// What was said is typed, changes the text, or is a request. One at a time, in the order it was said.
    private func decide(on text: String, source: String, alsoHeard: String?) {
        // What's typed into the pill is always a request, and so is the answer to a question.
        guard source.hasPrefix("voice"), phase != .awaitingReply, voice.sentence.judge != nil else { return start(Self.request(text), source: source, alsoHeard: alsoHeard) }
        let before = deciding
        toDecide += 1
        deciding = Task { [weak self] in
            await before?.value
            await self?.act(on: text, source: source, alsoHeard: alsoHeard)
            self?.toDecide -= 1
        }
    }

    /// A request reads better without the full stop the speech engine puts after everything.
    private static func request(_ text: String) -> String { text.hasSuffix("?") ? text : text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) }

    private func act(on said: String, source: String, alsoHeard: String?) async {
        // The one before it may have become a job.
        if isRunning { return handleSpeech(said, source: source, alsoHeard: alsoHeard) }
        var heard = try? await voice.sentence.heard(said, orMaybe: alsoHeard)
        guard !Task.isCancelled else { return }
        var text = said, other = alsoHeard
        if let heard, heard.otherIsRight, let alsoHeard {
            sessionLog?.write("“\(alsoHeard)” makes more sense than “\(said)”.")
            text = alsoHeard
            other = said
        }
        goesOnWithJob = heard?.goesOn
        if isDictating, var dictated = heard {
            let use = dictated.whileDictating(words: PilotEchoFilter.words(text).count)
            if use != dictated.use {
                sessionLog?.write("Dictating, so “\(text)” is typed, not taken as a request (\(dictated.why)).")
                dictated.use = use
                heard = dictated
            }
        }
        guard let heard, heard.use != .request else { return start(Self.request(text), source: source, alsoHeard: other, maySend: heard?.sends ?? false) }
        sessionLog?.write("Took “\(text)” as \(heard.use.rawValue) in \(heard.field?.app ?? "?") (\(heard.why))")
        if !showsTextField { releaseKeyboard() }
        let result: PilotScribe.Result
        switch heard.use {
        case .request: return
        case .aside: return
        case .words: result = await scribe.type(text, setup: dictation?.setup ?? .init(), in: heard.field, goesOn: heard.continues, tidy: heard.toldHow)
        case .newLine:
            let line = await scribe.newLine()
            result = line == .notHere ? await scribe.change(text, orMaybe: other, earlier: Array(sessionHistory.suffix(4))) : line
        case .edit: result = await scribe.change(text, orMaybe: other, earlier: Array(sessionHistory.suffix(4)))
        }
        // Pilot changed the text, so what was worked out about it no longer holds.
        voice.sentence.forget()
        guard !Task.isCancelled else { return }
        switch result {
        case .done:
            if let pid = PilotWindows.frontApp?.processIdentifier { userWordsIn[pid] = Date() }
            sessionHistory.append("User: \(text)\nYou: \(heard.use == .words ? "typed that into \(heard.field?.app ?? "the text")." : "did that to the text in \(heard.field?.app ?? "the app").")")
            wroteLately.append(heard.use == .words ? "typed “\(text.prefix(60))”" : heard.use == .newLine ? "started a new line" : "changed the text as asked: “\(text.prefix(60))”")
            if wroteLately.count > 4 { wroteLately.removeFirst() }
        case .notHere:
            start(Self.request(text), source: source, alsoHeard: other, maySend: heard.sends)
        case .failed(let why):
            sessionLog?.write("That didn't work: \(why).")
            if heard.use == .edit { start(Self.request(text), source: source, alsoHeard: other, maySend: heard.sends) } else { endDictation(why) }
        }
    }

    /// Words added while Pilot works. Talking doesn't pause it: what the words mean decides whether
    /// it keeps going and works them in, finishes the action in hand and rethinks, or stops.
    private func steer(_ text: String, source: String, alsoHeard: String?) {
        recorder?.added(text, source: source)
        log.append(PilotLogEntry(text: text, isUser: true))
        let began = Date()
        let heard = alsoHeard.map { text + " (or maybe: “\($0)”)" } ?? text
        Task { if (try? await voice.sentence.heard(text, orMaybe: alsoHeard))?.sends == true { maySend = true } }
        steering.add(text, handOver: heard) { [weak self] sense in
            guard let self, self.isRunning else { return }
            self.recorder?.note("Took “\(text)” as: \(sense.title) (\(Int(Date().timeIntervalSince(began) * 1000)) ms)")
            switch sense {
            case .nothing: break
            case .carryOn, .rethink:
                // About to send or delete something: that can't be added to or corrected afterwards.
                if self.phase == .confirming { self.resolveCountdown(false) }
            case .stop(let andDo):
                self.stop(reason: "Stopped", cause: "your voice (“\(text)”)")
                if andDo { self.start(text, source: source, alsoHeard: alsoHeard) }
            }
        }
    }

    // MARK: Writing

    /// From here on, what the user says is typed in the way `setup` says, where the cursor is.
    func frontAppName() -> String {
        guard let app = PilotWindows.frontApp, app.processIdentifier != getpid() else { return "" }
        return app.localizedName ?? ""
    }

    func noteWhatWorked(app: String, request: String, steps: [String]) async -> [String] {
        guard let provider = claudeProvider, let store else { return [] }
        var chat = ChatRequest(provider: provider, modelID: PilotScribe.tidyModel, systemPrompt: PilotAppNotes.takerInstructions,
                               messages: [APIMessage(role: .user, text: PilotAppNotes.takerQuestion(app: app, request: request, steps: steps))],
                               effort: .auto, webSearch: false, apiKey: store.apiKey(for: provider.id), customHeaders: store.headers(for: provider.id))
        chat.anthropicThinking = .off
        var text = ""
        do {
            for try await more in PilotScribe.words(of: chat, from: helperClient, within: .seconds(20), onUsage: { [weak self] in self?.recorder?.usage($0, model: PilotScribe.tidyModel) }) { text += more }
        } catch {
            sessionLog?.write("The note taker couldn't look at the steps: \(error.localizedDescription)")
            return []
        }
        return PilotAppNotes.lines(fromTaker: text, app: app, apps: Set(appNames))
    }

    func learned(_ note: String) {
        if let app = PilotAppNotes.add(note) { sessionLog?.write("Kept for next time in \(app): \(note)") }
    }

    func textBoxWithKeyboard() async -> String? {
        guard PilotAccessibility.focusIsText() == true else { return nil }
        let label = PilotAccessibility.focusedLabel() ?? ""
        return label.isEmpty ? "with no name" : label
    }

    func takeDictation(_ setup: PilotScribe.Setup) {
        guard settings.typesWhatISay else {
            sessionLog?.write("Dictation wasn't started: typing what's said is off in Settings.")
            return
        }
        let app = PilotWindows.frontApp
        dictation = (setup, app?.processIdentifier, "")
        quietField = nil
        quietApp = nil
        voice.sentence.forget()
        sessionLog?.write("Dictation on in \(app?.localizedName ?? "?") (\(setup.newLines ? "each on a new line" : "running on"); \(setup.style.isEmpty ? "as said" : setup.style)).")
    }

    /// `cause`: what ended it, for the log.
    func endDictation(_ cause: String) {
        guard dictation != nil else { return }
        dictation = nil
        voice.sentence.forget()
        sessionLog?.write("Dictation off: \(cause).")
    }

    private func makeScribe() -> PilotScribe {
        let scribe = PilotScribe()
        scribe.field = { [weak self] in await self?.fieldForWords() }
        scribe.select = { range in await Task.detached(priority: .userInitiated) { PilotFields.select(range) }.value }
        scribe.write = { [weak self] in await self?.writeDown($0) ?? false }
        scribe.press = { [weak self] in await self?.writeDown($0, asKeys: true) ?? false }
        scribe.menu = { [weak self] path in
            guard let self else { return false }
            if let why = self.trials?.forbids(.menu(path)) { self.sessionLog?.write(why); return false }
            let began = Date(), result = await self.chooseInMenu(path, command: .menu(path), checked: true)
            self.trials?.note(.action("menu \(path.joined(separator: " > "))", worked: result.succeeded, began: began, ended: Date()))
            self.sessionLog?.write("\(result.succeeded ? "✓" : "✗") menu \(path.joined(separator: " > "))\(result.detail.map { " — \($0)" } ?? "")")
            return result.succeeded
        }
        scribe.menus = { [weak self] in
            guard let self, let pid = PilotWindows.frontApp?.processIdentifier else { return "" }
            return await self.readMenus(of: pid).value
        }
        scribe.ask = { [weak self] question in
            guard let self, let provider = self.claudeProvider, let store = self.store else { return AsyncThrowingStream { $0.finish() } }
            let model = self.claudeModel
            let request = PilotWriter.request(question, model: model, provider: provider, apiKey: store.apiKey(for: provider.id), headers: store.headers(for: provider.id))
            return PilotScribe.words(of: request, from: self.helperClient, within: .seconds(8)) { self.recorder?.usage($0, model: model) }
        }
        scribe.tidy = { [weak self] said, soFar, setup in
            guard let self, let provider = self.claudeProvider, let store = self.store else { return said }
            let request = PilotScribe.tidyRequest(said, soFar: soFar, setup: setup, provider: provider, apiKey: store.apiKey(for: provider.id), headers: store.headers(for: provider.id))
            var text = ""
            for try await more in PilotScribe.words(of: request, from: self.helperClient, within: PilotScribe.longestTidying, onUsage: { self.recorder?.usage($0, model: PilotScribe.tidyModel) }) { text += more }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Never type into a password field, whoever has it open.
        scribe.blocked = { IsSecureEventInputEnabled() ? "a password field has the keyboard" : nil }
        scribe.note = { [weak self] in self?.sessionLog?.write($0) }
        return scribe
    }

    /// Types text, or presses keys, in the field that has the keyboard.
    private func writeDown(_ text: String, asKeys: Bool = false) async -> Bool {
        if !showsTextField { releaseKeyboard() }
        if let why = trials?.forbids(.key(text)) { sessionLog?.write(why); return false }
        let began = Date()
        lastInputAt = began
        var worked = true
        if asKeys {
            worked = await executor.execute(.key(text)).succeeded
        } else {
            let field = await PilotFields.current()
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where worked {
                // A field with one line has no room for more, and Return would send it off.
                if index > 0 { worked = field?.isArea == false ? await executor.execute(.type(" ", into: nil)).succeeded : await executor.execute(.key(returnKey(in: field))).succeeded }
                // Now and then Return only breaks the line, within the same point of a list (3 of some 60 times
                // in Notes; why isn't known). A second one, in place of that, starts the next.
                if index > 0, worked, field?.isArea == true, field?.isReadable == true, returnKey(in: field) == "return", await PilotFields.current()?.before.last == "\u{2028}" {
                    sessionLog?.write("Return only broke the line, so it's pressed again.")
                    _ = await executor.execute(.key("backspace"))
                    worked = await executor.execute(.key("return")).succeeded
                }
                if worked, !line.isEmpty { worked = await executor.execute(PilotClaudeAction.typing(line)).succeeded }
            }
            dictation?.written += text
        }
        trials?.note(.action(asKeys ? "key \(text)" : "write “\(text.replacingOccurrences(of: "\n", with: "⏎"))”", worked: worked, began: began, ended: Date()))
        sessionLog?.write("\(worked ? "✓" : "✗") \(asKeys ? "key \(text)" : "wrote “\(text.replacingOccurrences(of: "\n", with: "⏎"))”") (\(Int(Date().timeIntervalSince(began) * 1000)) ms)")
        return worked
    }

    /// Return starts a line in a document. Where people write messages it sends them, and there
    /// ⇧Return starts the line.
    private func returnKey(in field: PilotField?) -> String { Self.returnSends(in: field, app: PilotWindows.frontApp?.bundleIdentifier) ? "shift+return" : "return" }

    static func returnSends(in field: PilotField?, app: String?) -> Bool {
        // A browser that doesn't tell which field it is: better a line too many than a message sent.
        field?.isInPage ?? app.map(PilotDefaultApps.isBrowser) ?? false || app.map(PilotSafety.messagingBundleIDs.contains) == true
    }

    /// What Claude has to know when it's asked for something in between.
    var dictating: String? {
        dictation.map {
            "The user is dictating into this\($0.setup.style.isEmpty ? "" : " (\($0.setup.style))"), and goes on once you've done what they ask now. Leave the cursor where their next words belong, and don't start the dictation again unless how it's written has to change."
        }
    }

    /// Replies read out, when that's switched on, in the voice chosen in Settings → Voice.
    private func speakIfWanted(_ text: String) {
        guard settings.speakReplies else { return }
        say(text)
    }

    /// Says `text` in the chosen voice, cutting off whatever was still being said. When that
    /// provider can't (no key, no network, out of quota), the Mac's own voice says it, and the
    /// session log says why. Fetching and playing happen off the main thread.
    func say(_ text: String, onFallback: @escaping @MainActor (String) -> Void = { _ in }, onFinish: @escaping @MainActor (String?) -> Void = { _ in }) {
        let speech = settings.speech
        speaker.speak(text, settings: speech, keys: SkyfallStore.shared.speechKeys, onFallback: { [weak self] why in
            self?.sessionLog?.write("Voice: \(speech.provider.name) couldn't read the reply out (\(why)), so the Mac's own voice did.")
            onFallback(why)
        }, onFinish: onFinish)
    }

    // MARK: Bubbles

    /// Shows a reply in the black bubble under the capsule; it fades after a reading-time delay.
    func showCapsuleBubble(_ text: String) {
        sessionLog?.write("Bubble: \(text)")
        presentBubble(placedBubble(text, near: nil))
    }

    /// Shows a reply card in its own small window (so it can be closed and hovered), and hides it
    /// after a generous reading time. Hovering it keeps it up; new requests don't clear it.
    func presentBubble(_ bubble: PilotOverlayModel.Bubble) {
        trials?.note(.said(bubble.text))
        shownMessages.removeAll { Date().timeIntervalSince($0.at) > 90 }
        shownMessages.append((bubble.text, Date()))
        overlay.bubble = bubble
        let window = bubbleWindow ?? PilotBubbleWindow()
        if bubbleWindow == nil { bubbleWindow = window; applyCaptureHiding() }
        let hosting = NSHostingView(rootView: PilotBubbleCard(
            text: bubble.text,
            style: overlay.bubbleStyle,
            width: bubble.size.width,
            onClose: { [weak self] in self?.dismissBubble() },
            onHover: { [weak self] hovering in self?.bubbleHovered = hovering }
        ))
        window.contentView = hosting
        // The text's real height can differ a little from the estimate used for placing it.
        let height = max(bubble.size.height, ceil(hosting.fittingSize.height))
        let frame = PilotGeometry.appKitRect(fromGlobal: CGRect(origin: bubble.origin, size: CGSize(width: bubble.size.width, height: height)))
        window.setFrame(frame, display: true)
        window.alphaValue = 1
        window.orderFrontRegardless()
        bubbleHideTask?.cancel()
        let id = bubble.id
        // Long enough to read at a glance, about three words a second, then out of the way: 4 to 10 s.
        let words = Double(PilotEchoFilter.words(bubble.text).count)
        let seconds = min(10, max(4, 1.5 + words / 3))
        bubbleHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            // Still being read (pointer on it) or Pilot is waiting on an answer: keep it.
            while let self, !Task.isCancelled, self.overlay.bubble?.id == id, self.bubbleHovered || self.phase == .awaitingReply {
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled, self.overlay.bubble?.id == id else { return }
            self.dismissBubble()
        }
    }

    func dismissBubble() {
        bubbleHideTask?.cancel()
        overlay.bubble = nil
        bubbleHovered = false
        bubbleWindow?.orderOut(nil)
    }

    func resolveCountdown(_ allowed: Bool) {
        guard let continuation = countdownContinuation else { return }
        countdownContinuation = nil
        overlay.countdown = nil
        continuation.resume(returning: allowed)
    }

    // MARK: Log

    private func appendLog(_ text: String) {
        log.append(PilotLogEntry(text: text, isUser: false))
        if log.count > 200 { log.removeFirst(log.count - 200) }
        writeLog(text)
    }


    private func prepareLog() {
        guard SkyfallDeveloper.isOn else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Skyfall", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        logFile = folder.appendingPathComponent("skyfall.log")
    }

    private func writeLog(_ text: String) {
        sessionLog?.detail(text)
        guard let logFile, SkyfallDeveloper.isOn else { return }
        let line = ISO8601DateFormatter().string(from: Date()) + " " + text + "\n"
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: logFile)
        }
    }
}

// MARK: - Run context

extension PilotController: PilotRunContext {
    /// Between two quick actions (cmd+T then typing), waits for the first one's effect to land
    /// and settle, instead of the model guessing a fixed delay.
    private func settleAfterPreviousAction() async {
        guard let last = lastInputAt, Date().timeIntervalSince(last) < 1.5, capture.isRunning else { return }
        // After a click, what it closed or opened can take longer to go than a key's effect: a click on
        // the page straight after "Done" closed a dialog did nothing, twice (19 December 2026).
        let afterClick = lastClickAt != nil
        if await capture.waitForChange(since: last, timeout: .milliseconds(afterClick ? 300 : 180)) {
            await capture.waitUntilSettled(quiet: .milliseconds(afterClick ? 150 : 90), timeout: .milliseconds(afterClick ? 900 : 600))
        }
    }

    /// More than this share of the screen changing is something showing, not just a spinner.
    static let muchOfTheScreen: CGFloat = 0.015

    /// `wait N` means "until something happens, at most N ms". If the screen is still busy
    /// (a page loading), it ends once that settles. If it's already still, it waits for the
    /// next change (an opponent's move, a reply arriving) and ends right after it.
    private func waitForScreen(upTo ms: Int) async {
        let budget = min(ms, 8000)
        guard capture.isRunning else {
            try? await Task.sleep(for: .milliseconds(budget))
            return
        }
        let clock = ContinuousClock()
        let start = clock.now
        // A wait of a second or less right after an action is for that action to show, not for
        // something later: it ends once that has shown and settled, or hasn't begun within 0.6 s.
        // Waiting for a next change instead cost a full second where none came, in 77 of 439 replies
        // that acted (19 December 2026). Longer waits are for what comes later, such as a move.
        if budget <= 1000, let last = lastInputAt, Date().timeIntervalSince(last) < 1.5 {
            let left = max(0, 600 - Int(Date().timeIntervalSince(last) * 1000))
            if await capture.waitForChange(since: last, timeout: .milliseconds(left)) {
                // A button lighting up is how a dialog begins: a moment more for what it opens.
                let more = clock.now + .milliseconds(400)
                while clock.now < more, !capture.hasChangedMuch(since: last, share: Self.muchOfTheScreen) {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                await capture.waitUntilSettled(quiet: .milliseconds(150), timeout: .milliseconds(budget))
                lastWaitEnd = "ended once the last action had shown (\(capture.lastChangeDescription))"
            } else {
                lastWaitEnd = "nothing changed after the last action"
            }
            return
        }
        var limit = budget
        if capture.secondsSinceLastChange < 0.25 {
            await capture.waitUntilSettled(quiet: .milliseconds(150), timeout: .milliseconds(min(budget, 2500)))
            let settling = (clock.now - start).milliseconds
            // That quick was only the last action showing (a pressed button), not what it leads to.
            guard settling < 300 else {
                lastWaitEnd = "screen was already moving; ended when it settled (\(capture.lastChangeDescription))"
                return
            }
            // A short wait is for something that loads, and it may have already. A long one is for
            // something that's still to come.
            limit = budget >= 3000 ? budget - settling : min(budget - settling, 1200)
        }
        let waiting = Date()
        if await capture.waitForChange(since: waiting, timeout: .milliseconds(max(0, limit))) {
            // A spinner or a button lighting up is how a dialog or a page begins, not what it shows: what
            // comes after it is given a moment more. A Save dialog was missed that way, and a file that was
            // never saved was looked for for half a minute (18 December 2026).
            if !capture.hasChangedMuch(since: waiting, share: Self.muchOfTheScreen) {
                let more = clock.now + .milliseconds(min(1500, max(0, budget - (clock.now - start).milliseconds)))
                while clock.now < more, !capture.hasChangedMuch(since: waiting, share: Self.muchOfTheScreen) {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            let remaining = budget - (clock.now - start).milliseconds
            await capture.waitUntilSettled(quiet: .milliseconds(150), timeout: .milliseconds(max(200, min(remaining, 1500))))
            lastWaitEnd = "ended when the screen changed (\(capture.lastChangeDescription))"
        } else {
            lastWaitEnd = "nothing changed" + (limit == budget ? "; waited the full time" : "")
        }
    }

    /// Short, readable form of an action for the session history (includes typed text).
    static func historyText(_ command: PilotCommand) -> String {
        switch command {
        case .type(let text, let into):
            return "typed “\(text.prefix(60))”" + (into.map { " into \($0.summary)" } ?? "")
        case .paste(let text, let into):
            return "pasted “\(text.prefix(60).replacingOccurrences(of: "\t", with: " ⇥ "))”" + (into.map { " into \($0.summary)" } ?? "")
        case .key(let combo): return "pressed \(combo)"
        case .openURL(let url, _): return "opened \(url)"
        default: return command.summary
        }
    }

    /// The front app is a web browser (the default one, or a well-known one).
    static var frontAppIsBrowser: Bool {
        let front = PilotWindows.frontApp
        if let browser = PilotDefaultApps.browserName, appMatches(front?.localizedName, browser) { return true }
        return PilotDefaultApps.isBrowser(front?.bundleIdentifier ?? "")
    }

    // MARK: Navigating like a person

    /// Opens an app the way a person does, with Spotlight: ⌘Space, the name, and there it is. The user sees
    /// it happen, but it's macOS itself that's asked to open the app, so it's always the right one, and it
    /// comes a second sooner than by pressing Return.
    private func openLikeAPerson(_ requested: String, command: PilotCommand) async -> PilotCommandResult {
        let started = Date()
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult {
            PilotCommandResult(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(started) * 1000))
        }
        let name = requested
        if PilotWindows.frontApp?.localizedName?.lowercased() == name.lowercased() { return result(true, "\(name) is already in front") }
        let lower = (PilotApps.aliases[name.lowercased()] ?? name).lowercased()
        let running = NSWorkspace.shared.runningApplications.first { ($0.localizedName ?? "").lowercased() == lower }
        let defaultURL = name == PilotDefaultApps.browserName ? PilotDefaultApps.browserURL : (name == PilotDefaultApps.mailName ? PilotDefaultApps.mailURL : nil)
        guard let url = running?.bundleURL ?? defaultURL ?? PilotApps.applicationURL(named: name) else {
            let close = PilotApps.suggestions(for: name)
            return result(false, "No app named “\(name)” is installed." + (close.isEmpty ? "" : " The user probably said it differently; installed apps with a close name: \(close.joined(separator: ", ")). If one fits, open it instead of asking"))
        }
        let shown = running?.localizedName ?? PilotDefaultApps.displayName(url) ?? name
        defer {
            if running == nil, let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL == url }) { launchedApps.insert(app) }
        }
        releaseKeyboard()
        capsuleWindow?.ignoresMouseEvents = true
        defer { updateCapsuleHitArea() }
        var spotlightOpened = false, starting: Task<Void, Never>?
        do {
            // The user's own Spotlight shortcut, or the F4 Spotlight key if that's off, else the
            // Spotlight icon in the menu bar.
            // The key toggles: start from closed, or it would close a panel that's already up.
            await closeSpotlight()
            if running == nil {
                // It starts while the name is being typed, which saves about a second.
                let quietly = NSWorkspace.OpenConfiguration()
                quietly.activates = false
                starting = Task { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: quietly) }
            }
            let opener = PilotSpotlight.opener()
            try await input.pressKey(opener.keyCode, flags: opener.flags)
            // Spotlight isn't always running, and then takes a moment to launch.
            spotlightOpened = await waitForSpotlight(open: true, timeout: .milliseconds(1500))
            if !spotlightOpened {
                recorder?.note("Spotlight not recognised; floating windows: " + PilotSpotlight.floatingWindowSummary())
            }
            if !spotlightOpened, PilotSpotlight.pressMenuBarIcon() {
                spotlightOpened = await waitForSpotlight(open: true, timeout: .milliseconds(900))
            }
            // Only type once Spotlight's search field is really on screen; otherwise the name would
            // land in whatever app is in front.
            if spotlightOpened {
                sessionLog?.detail("Spotlight open after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                try await Task.sleep(for: .milliseconds(60))
                try await input.type(shown, quickly: true)
                sessionLog?.detail("Spotlight typed after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                // Long enough to see what was typed. Then the search goes, and the app comes.
                try await Task.sleep(for: .milliseconds(120))
                try await input.pressKey(opener.keyCode, flags: opener.flags)
                if !(await waitForSpotlight(open: false, timeout: .milliseconds(250))) { await closeSpotlight() }
            }
        } catch {
            // Stopped halfway: don't leave the search open.
            await Task { await self.closeSpotlight() }.value
            return result(false, "interrupted")
        }
        // Told to come forward while it's still starting, an app finishes starting and stays behind (12 of 20
        // times, 18 December 2026). Once it has started, it comes within 50 ms.
        if let starting {
            await starting.value
            _ = await waitUntil(timeout: .seconds(4)) { NSWorkspace.shared.runningApplications.first { $0.bundleURL == url }?.isFinishedLaunching == true }
        }
        let forward = NSWorkspace.OpenConfiguration()
        forward.activates = true
        for attempt in 1... {
            do {
                guard try await Self.launch(url, forward, within: .seconds(6)) != nil else {
                    return result(false, "It hasn't opened yet: macOS may be asking something about it on screen. Look at what it says.")
                }
            } catch { return result(false, error.localizedDescription) }
            if await waitForFront(shown, timeout: .milliseconds(attempt == 1 ? 350 : 1000)) { break }
            guard attempt < 3 else { return result(false, "\(shown) didn't come to the front") }
            recorder?.note("\(shown) stayed behind; asking for it again.")
        }
        recorder?.note("Opened \(shown) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        // A window that was there already may stay behind.
        if running != nil { await bringWindowForward(named: shown) }
        return result(true)
    }

    /// An app can become active while its window stays behind the previous app's (seen with
    /// Notes, Finder, Calendar, System Settings). Make sure its window is the one on top, opening
    /// a window if it has none, so the next keys and clicks reach it.
    private func bringWindowForward(named name: String) async {
        guard let app = PilotWindows.frontApp, Self.appMatches(app.localizedName, name) else { return }
        let pid = app.processIdentifier
        if await waitUntil(timeout: .milliseconds(150), { PilotWindows.appWindowIsInFront(pid: pid) }) { return }
        if PilotWindows.windowCount(pid: pid) == 0, let url = app.bundleURL {
            // No window at all: "reopen" it, as clicking its Dock icon would.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } else {
            PilotWindows.raiseWindows(of: app)
        }
        let raised = await waitUntil(timeout: .milliseconds(700), { PilotWindows.appWindowIsInFront(pid: pid) })
        recorder?.note(raised ? "Brought \(name)'s window to the front" : "\(name) is active but its window isn't on top. Windows, front to back: " + PilotWindows.summary())
    }

    private func waitUntil(timeout: Duration, _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return condition()
    }

    /// Whether Spotlight's search panel is on screen.
    nonisolated static func spotlightIsOpen() -> Bool {
        PilotSpotlight.isOpen()
    }

    /// Closes Spotlight if it's up. With text in it, the first Escape only clears the text.
    private func closeSpotlight() async {
        for _ in 0..<3 where Self.spotlightIsOpen() {
            try? await input.press("escape")
            _ = await waitForSpotlight(open: false, timeout: .milliseconds(400))
        }
    }

    private func waitForSpotlight(open: Bool, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < timeout {
            if Self.spotlightIsOpen() == open { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return Self.spotlightIsOpen() == open
    }

    /// Goes to a web address in the browser's current tab by typing it into the address bar.
    private func goToAddressLikeAPerson(_ address: String, newTab: Bool, newWindow: Bool = false, command: PilotCommand) async -> PilotCommandResult {
        let started = Date()
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult {
            PilotCommandResult(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(started) * 1000))
        }
        let browser = PilotDefaultApps.resolve("browser", userRequest: workspace.userRequest, defaultBrowser: PilotDefaultApps.browserName, defaultMail: PilotDefaultApps.mailName)
        let usable = !browser.isEmpty && browser.lowercased() != "browser"
        if usable, !Self.appMatches(PilotWindows.frontApp?.localizedName, browser) {
            let opened = await openLikeAPerson(browser, command: .open(browser))
            if !opened.succeeded { return fallbackOpen(address, result: result) }
            // Its window may still be sliding in; keys pressed now would be lost.
            await capture.waitUntilSettled(quiet: .milliseconds(150), timeout: .milliseconds(800))
        }
        // Never type the address unless the browser is really in front: it would go into
        // whatever app is (Skyfall's own chat box included).
        let browserInFront = usable ? await waitForFront(browser, timeout: .milliseconds(1500)) : Self.frontAppIsBrowser
        guard browserInFront else { return fallbackOpen(address, result: result) }
        releaseKeyboard()
        navigationTitleBefore = PilotWindows.frontWindowTitle()
        var leftAt = Date()
        do {
            // A browser with no window open: make one first (counted from the window list, which,
            // unlike accessibility, every browser answers quickly).
            let windows = PilotWindows.frontApp.map { PilotWindows.windowCount(pid: $0.processIdentifier) } ?? -1
            if windows == 0, !newWindow {
                try await input.press("cmd+n")
                try await Task.sleep(for: .milliseconds(700))
            }
            let before = PilotAccessibility.focusedElementSignature()
            // A new tab or window puts the keyboard in its address bar by itself; otherwise ⌘L.
            let pressed = Date()
            try await input.press(newWindow ? "cmd+n" : newTab ? "cmd+t" : "cmd+l")
            if newWindow, let pid = PilotWindows.frontApp?.processIdentifier {
                _ = await waitUntil(timeout: .milliseconds(1500)) { PilotWindows.windowCount(pid: pid) > windows }
            }
            let clock = ContinuousClock()
            let waitStart = clock.now
            var cameUp = false
            while clock.now - waitStart < .milliseconds(800) {
                if PilotAccessibility.focusedElementSignature() != before { cameUp = true; break }
                // A browser that tells nothing through accessibility still shows its new tab or address bar.
                if newTab || newWindow, capture.hasChangedMuch(since: pressed) { cameUp = true; break }
                try await Task.sleep(for: .milliseconds(40))
            }
            try await Task.sleep(for: .milliseconds(newTab || newWindow ? 250 : 100))
            // Nothing showed that the keyboard is in an address bar now. One browser kept its empty page,
            // with no address bar on it, and the address typed went nowhere (18 December 2026). ⌘L is the
            // address bar in every browser.
            if newTab || newWindow, !cameUp {
                recorder?.note("No address bar came up with the new \(newWindow ? "window" : "tab"), so ⌘L")
                try await input.press("cmd+l")
                try await Task.sleep(for: .milliseconds(250))
            }
            // The full address, so the browser goes exactly there instead of auto-completing to
            // something from history ("youtube.com" → an old YouTube search).
            let typed = address.lowercased().hasPrefix("http") ? address : "https://" + address
            let host = typed.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "").lowercased()
            try await input.type(typed, quickly: true)
            // Where the browser lets Pilot read its address field, make sure the address is in it.
            if !newTab, !newWindow, let value = PilotAccessibility.focusedValueNow()?.lowercased(), !value.contains(host) {
                recorder?.note("The address didn't land; typing it again")
                try await input.press("cmd+l")
                try await Task.sleep(for: .milliseconds(250))
                try await input.press("cmd+a")
                try await input.type(typed)
            }
            // Remove any inline completion the browser added after the cursor, then go.
            try await input.press("forwarddelete")
            var titleAtReturn = PilotWindows.frontWindowTitle()
            leftAt = Date()
            try await input.press("return")
            // Still sitting in the field? Return didn't register.
            try await Task.sleep(for: .milliseconds(300))
            if PilotAccessibility.focusedValueNow()?.lowercased().contains(host) == true {
                try await input.press("return")
            }
            // Nothing at all moved after Return: the address went nowhere. Reported as done, a 6 s wait for
            // the page followed, and then the model typed it again itself (18 December 2026).
            if await !navigationBegan(since: leftAt, titleBefore: titleAtReturn) {
                recorder?.note("Nothing moved after the address was typed; typing it again where ⌘L puts it")
                try await input.press("cmd+l")
                try await Task.sleep(for: .milliseconds(250))
                try await input.press("cmd+a")
                try await input.type(typed)
                try await input.press("forwarddelete")
                titleAtReturn = PilotWindows.frontWindowTitle()
                leftAt = Date()
                try await input.press("return")
                if await !navigationBegan(since: leftAt, titleBefore: titleAtReturn) {
                    return result(false, "the address was typed twice and nothing happened: look at the screen")
                }
            }
        } catch {
            return result(false, "interrupted")
        }
        lastNavigationAt = leftAt
        navigationIsAddress = true
        return result(true, newWindow ? "typed into a new window's address bar" : newTab ? "typed into a new tab's address bar" : "typed into the address bar")
    }

    /// Whether going to an address got anywhere: the title changed, or more of the window than a cursor
    /// or a lit-up button was redrawn. Browsers show that within a moment, even before the page comes.
    private func navigationBegan(since left: Date, titleBefore: String?) async -> Bool {
        let clock = ContinuousClock(), start = clock.now
        while clock.now - start < .milliseconds(1200) {
            if PilotWindows.frontWindowTitle() != titleBefore || capture.hasChangedMuch(since: left) { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    private func fallbackOpen(_ address: String, result: (Bool, String?) -> PilotCommandResult) -> PilotCommandResult {
        guard let url = URL(string: address.contains("://") ? address : "https://" + address), url.scheme != nil else { return result(false, "bad URL") }
        navigationTitleBefore = PilotWindows.frontWindowTitle()
        navigationIsAddress = true
        lastNavigationAt = Date()
        return workspace.openURL(url) ? result(true, "opened in the default browser") : result(false, "couldn't open the link")
    }

    /// Whether the front app looks like `name` ("Phi", "Google Chrome", "Mail").
    nonisolated static func appMatches(_ appName: String?, _ name: String) -> Bool {
        guard let app = appName?.lowercased(), !app.isEmpty else { return false }
        let want = name.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        guard !want.isEmpty else { return false }
        return app == want || app.contains(want) || want.contains(app)
    }

    private func waitForFront(_ name: String, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < timeout {
            if Self.appMatches(PilotWindows.frontApp?.localizedName, name) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return Self.appMatches(PilotWindows.frontApp?.localizedName, name)
    }

    func status(_ text: String) {
        status = text
    }

    func setThinking(_ thinking: Bool) {
        overlay.isThinking = thinking
        if thinking, phase != .confirming { phase = .thinking; if status.isEmpty { status = "Thinking" } }
    }

    func record(_ timing: PilotTurnTiming) {
        timings.append(timing)
        if timings.count > 100 { timings.removeFirst(timings.count - 100) }
        recorder?.timing(timing)
    }

    func reply(_ text: String) {
        showBubble(text, near: nil)
    }

    func trace(_ text: String) {
        sessionLog?.detail(text)
    }

    func note(_ text: String) { recorder?.note(text) }

    func stepBegan(_ turn: Int, scene: PilotScene, frame: PilotEncodedFrame) {
        recorder?.beginStep(turn, scene: scene, frame: frame)
    }

    func recordInput(system: String, text: String, thinking: String) {
        recorder?.input(system: system, text: text, thinking: thinking)
    }

    func recordUsage(_ usage: TokenUsage, model: String) { recorder?.usage(usage, model: model) }

    var hasNewWords: Bool { steering.hasWords }
    var mustRethink: Bool { steering.mustRethink }
    func clearToAct() async { await steering.clearToAct() }
    func wordsSorted() async { await steering.sorted() }

    func takeSteering() -> [String] {
        let words = steering.take()
        guard !words.isEmpty else { return [] }
        workspace.userRequest += " " + words.joined(separator: " ")
        recorder?.note("Gave the model what you added: " + words.joined(separator: " / "))
        thread.add(words)
        return words
    }
}

// MARK: - The Claude engine's eyes and hands

extension PilotController: PilotDesk {
    /// The size Anthropic recommends for general desktop use.
    nonisolated static let claudeScreenSize: CGFloat = 1280

    func handsOver(_ ask: String?) {
        if let ask {
            handedOver = true
            phase = .waiting
            waitLeft = nil
            overlay.isThinking = false
            // Their own pointer, where they left it.
            input.returnPointer()
            showCapsuleBubble(ask)
            speakIfWanted(ask)
        } else {
            handedOver = false
            if phase == .waiting { phase = .acting }
            // Skyfall's cursor goes on from where theirs is now.
            if isRunning { input.resetCursor() }
        }
    }

    func waitsBySelf(_ why: String?) {
        if let why {
            phase = .waiting
            waitLeft = nil
            overlay.isThinking = false
            showCapsuleBubble(why)
        } else if phase == .waiting {
            phase = .acting
        }
    }

    var pausesBeforeRisks: Bool { settings.safetyPauses }
    var typesWhatTheySay: Bool { settings.typesWhatISay }

    func surroundings() -> String {
        return [
            "It is " + Date().formatted(date: .complete, time: .shortened) + ".",
            PilotThisMac.describe(PilotThisMac.setup(), usable: pixels(of: usableArea)),
            PilotFields.now().flatMap { field in
                field.isArea && field.isReadable ? "The cursor is in the text in \(field.app), on " + (field.lineIsEmpty ? "an empty line" : "the line “\(String((field.shown(field.lineRange)).prefix(60)))”") + (field.lineMark == nil ? "" : ", in a list") + ". What they want written belongs there unless they say where else." : nil
            } ?? "",
            "App in front: \(inFront). Default browser: \(PilotDefaultApps.browserName ?? "unknown").",
            "Installed apps: " + appNames.joined(separator: ", ") + ".",
            namesGiven.isEmpty ? "" : "Names and addresses they use, which may be misheard as something that sounds like them: " + namesGiven.joined(separator: ", ") + "."
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The part of the screen that windows can fill, in points.
    var usableArea: CGRect {
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        let screen = NSScreen.screens.first { PilotGeometry.globalRect(fromAppKit: $0.frame).intersects(display.insetBy(dx: 2, dy: 2)) }
        return screen.map { PilotGeometry.globalRect(fromAppKit: $0.visibleFrame) } ?? display
    }

    /// A place on the display, in the pixels of the pictures Claude gets.
    private func pixels(of area: CGRect) -> CGRect {
        let screen = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        // The picture may show only the window being worked in.
        let display = lastFrame?.displayBounds ?? screen
        let size = lastFrame?.pixelSize ?? { let scale = min(1, Self.claudeScreenSize / max(display.width, display.height, 1)); return CGSize(width: display.width * scale, height: display.height * scale) }()
        return PilotGeometry.imageRect(fromScreenRect: area, imageSize: size, displayBounds: display)
    }

    func news(since known: PilotSituation) async -> (text: String?, situation: PilotSituation) {
        // The reply has ended: its callouts are all asked for.
        closeCallouts()
        var known = known
        let app = PilotWindows.frontApp, name = app?.localizedName ?? ""
        var menus = ""
        if let pid = app?.processIdentifier, pid != getpid(), !known.menusOf.contains(name) {
            let began = Date()
            menus = await Task.detached(priority: .userInitiated) { PilotMenus.listing(PilotMenus.read(pid)) }.value
            recorder?.note("Read the menus of \(name) in \(Int(Date().timeIntervalSince(began) * 1000)) ms (\(menus.count) characters).")
        }
        let windows = PilotArranger.listing(PilotWindows.list(), pixels: { self.pixels(of: $0) })
        let drawn = overlay.drawings.contains { $0.number > 0 } || !pendingDrawings.isEmpty || !known.drawn.isEmpty ? PilotMarkLayout.listing(drawnList) : nil
        var text = known.news(windows: windows, app: name, menus: menus, drawn: drawn)
        // With an app's menus the first time in a job, what was found to work in it before.
        if !menus.isEmpty, let notes = PilotAppNotes.listing(for: name) { text = [text, notes].compactMap { $0 }.joined(separator: "\n\n") }
        return (text, known)
    }

    var inFront: String {
        (PilotWindows.frontApp?.localizedName ?? "none") + (PilotWindows.frontWindowTitle().map { " (window “\($0)”)" } ?? "") + (PilotWindows.systemMessage() == nil ? "" : ", with a message from macOS in front of it")
    }

    var appNames: [String] {
        PilotInstalledApps.all().keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var hasReacted: Bool {
        guard let lastInputAt, capture.isRunning else { return true }
        return capture.changed(since: lastInputAt)
    }

    func frontWindow() async throws -> PilotFrame {
        let frame = try await freshFrame().frame
        return PilotWindows.frontArea().map { frame.cropped(to: $0) } ?? frame
    }

    func place(for move: PilotWindowMove, little: Bool) -> (app: String, area: CGRect)? {
        guard let app = PilotWindows.frontApp, let name = app.localizedName, let window = PilotWindows.list().first(where: { $0.pid == app.processIdentifier && !$0.putAside }) else { return nil }
        return (name, move.frame(of: window.bounds, in: usableArea, little: little))
    }

    func aim(at point: CGPoint) {
        guard isRunning, aiming == nil else { return }
        takeMouse()
        aiming = Task { [weak self] in try? await self?.input.move(to: point) }
    }

    func workspace() async throws -> PilotFrame {
        let frame = try await freshFrame().frame
        let open = PilotWindows.list().filter { !$0.putAside }.map(\.bounds)
        guard let front = PilotWindows.frontArea() else { return frame }
        return frame.cropped(to: open.reduce(front) { $0.union($1) }.intersection(frame.displayBounds))
    }

    func screenshot() async throws -> (frame: PilotEncodedFrame, changed: Bool) {
        let (whole, changed) = try await freshFrame()
        let focus = Self.focusArea(display: whole.displayBounds, front: PilotWindows.frontArea())
        let frame = focus.map { whole.cropped(to: $0) } ?? whole
        guard var encoded = await Task.detached(priority: .userInitiated, operation: {
            PilotFrameEncoder.encode(frame, maxDimension: Self.claudeScreenSize, quality: 0.65)
        }).value else { throw PilotCaptureError.noFrame }
        encoded.isPart = focus != nil
        lastFrame = encoded
        return (encoded, changed)
    }

    /// Room kept around the window, for menus and popups that reach past its edge.
    nonisolated static let focusMargin: CGFloat = 24

    /// The part of the display Claude's picture shows: the window being worked in, when the whole
    /// display squeezed into 1280 pixels would make its text much smaller. On a 2240-point display a
    /// web app's text came out about 7 pixels high, Claude couldn't read the note it needed and went
    /// round in circles (19 December 2026). nil: the whole display.
    nonisolated static func focusArea(display: CGRect, front: CGRect?) -> CGRect? {
        guard let front, display.width > 0, display.height > 0 else { return nil }
        let area = front.insetBy(dx: -focusMargin, dy: -focusMargin).intersection(display)
        guard !area.isNull, area.width > 200, area.height > 150 else { return nil }
        let before = min(1, claudeScreenSize / max(display.width, display.height))
        let after = min(1, claudeScreenSize / max(area.width, area.height))
        return after >= before * 1.25 ? area : nil
    }

    /// The screen once the last action has shown, and whether anything moved since that action.
    private func freshFrame() async throws -> (frame: PilotFrame, changed: Bool) {
        if !capture.isRunning { await startCaptureIfPossible() }
        await capture.updateExcludedWindows(ownWindowIDs())
        ignoreWhatIsNotTheWork()
        try await waitForPage()
        var changed = true
        if let last = lastInputAt, capture.isRunning {
            if Date().timeIntervalSince(last) < 3 {
                _ = await capture.waitForChange(since: last, timeout: .milliseconds(250))
                await capture.waitUntilSettled(quiet: .milliseconds(140), timeout: .milliseconds(900))
                // A menu or a dialog often comes a moment after the button has lit up. Seen too early, what
                // was clicked looks as if it did nothing.
                if let clicked = lastClickAt, Date().timeIntervalSince(clicked) < 0.75, !capture.hasChangedMuch(since: clicked) {
                    while Date().timeIntervalSince(clicked) < 0.75, !capture.hasChangedMuch(since: clicked) { try await Task.sleep(for: .milliseconds(25)) }
                    await capture.waitUntilSettled(quiet: .milliseconds(140), timeout: .milliseconds(600))
                }
            }
            changed = capture.changed(since: last)
        }
        let frame: PilotFrame
        if let latest = capture.latestFrame() {
            frame = latest
        } else {
            frame = try await PilotScreenCapture.screenshot(display: displayID(for: overlay.displayBounds), excluding: ownWindowIDs())
        }
        return (frame, changed)
    }

    /// Pilot's own pill, the menu bar's clock, the Dock and the windows Stage Manager has put aside
    /// all move by themselves. None of that says that anything has happened.
    private func ignoreWhatIsNotTheWork() {
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds, usable = usableArea
        var regions = PilotWindows.list().filter(\.putAside).map { $0.bounds.insetBy(dx: -30, dy: -30) }
        if let capsule = capsuleWindow { regions.append(PilotGeometry.globalRect(fromAppKit: capsule.frame).insetBy(dx: -8, dy: -8)) }
        regions.append(CGRect(x: display.minX, y: display.minY, width: display.width, height: max(0, usable.minY - display.minY)))
        regions.append(CGRect(x: display.minX, y: usable.maxY, width: display.width, height: max(0, display.maxY - usable.maxY)))
        regions.append(CGRect(x: display.minX, y: usable.minY, width: max(0, usable.minX - display.minX), height: usable.height))
        regions.append(CGRect(x: usable.maxX, y: usable.minY, width: max(0, display.maxX - usable.maxX), height: usable.height))
        capture.setIgnoredRegions(regions.filter { $0.width > 0 && $0.height > 0 })
    }

    /// After going to an address, waits until the browser shows the page, so nobody is shown a blank one.
    private func waitForPage() async throws {
        guard let left = lastNavigationAt else { return }
        let before = navigationTitleBefore, isAddress = navigationIsAddress
        lastNavigationAt = nil
        navigationTitleBefore = nil
        guard Date().timeIntervalSince(left) < 6, Self.frontAppIsBrowser else { return }
        let deadline = left.addingTimeInterval(isAddress ? 6 : 1.5)
        var why: String?
        while why == nil, Date() < deadline {
            why = PilotPageLoad.arrival(titleBefore: before, titleNow: PilotWindows.frontWindowTitle(), redrawn: capture.changedFraction(since: left),
                                        sinceLeaving: Date().timeIntervalSince(left), isAddress: isAddress)
            if why == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        // The title comes before the page: let it paint.
        await capture.waitUntilSettled(quiet: .milliseconds(140), timeout: .milliseconds(700))
        recorder?.note("The page was there after \(Int(Date().timeIntervalSince(left) * 1000)) ms (\(why ?? "gave up waiting")).")
    }

    func closeUp(_ region: CGRect, of frame: PilotEncodedFrame) async -> Data? {
        let a = frame.screenPoint(fromImagePoint: region.origin)
        let b = frame.screenPoint(fromImagePoint: CGPoint(x: region.maxX, y: region.maxY))
        let area = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        guard let close = try? await PilotScreenCapture.closeUp(of: area, display: displayID(for: frame.displayBounds), excluding: ownWindowIDs(), maxDimension: Self.claudeScreenSize) else { return nil }
        return await Task.detached(priority: .userInitiated) { PilotFrameEncoder.encode(close, maxDimension: Self.claudeScreenSize, quality: 0.75)?.jpeg }.value
    }

    func perform(_ command: PilotCommand, modifiers: CGEventFlags, frame: PilotEncodedFrame, checked: Bool) async -> PilotCommandResult {
        let began = Date()
        // Anything but another drawing: the callouts asked for so far are all there are of this reply.
        if case .mark = command {} else { closeCallouts() }
        lastWaitEnd = nil
        if let aiming { aiming.cancel(); await aiming.value; self.aiming = nil }
        ignoreWhatIsNotTheWork()
        var result: PilotCommandResult
        if let trials, let why = trials.forbids(command, at: { if case .point(let p) = $0 { frame.screenPoint(fromImagePoint: p) } else { nil } }) {
            result = PilotCommandResult(command: command, succeeded: false, detail: why, milliseconds: 0)
        } else if let trials, let why = await trials.holdsBack(command, at: { if case .point(let p) = $0 { frame.screenPoint(fromImagePoint: p) } else { nil } }) {
            result = PilotCommandResult(command: command, succeeded: false, detail: why, milliseconds: 0)
        } else if let why = replacesUserWords(command) {
            recorder?.note("Held back: \(why)")
            result = PilotCommandResult(command: command, succeeded: false, detail: why, milliseconds: 0)
        } else if settings.safetyPauses, !maySend, await wouldSend(command, in: frame) {
            recorder?.note("Held back, since nobody asked for anything to be sent: \(command.summary)")
            result = PilotCommandResult(command: command, succeeded: false, detail: "Not done: that would or could send, post or order something, and the user hasn't asked for that. If it's for something else, click that instead. Otherwise leave it ready for them and finish.", milliseconds: 0)
        } else if case .open(let target) = command {
            result = await open(target, command: command)
        } else if case .openWindow(let target) = command {
            result = await openWindow(target, command: command)
        } else if case .hold(let seconds, let afterStill) = command {
            result = await hold(seconds, afterStill: afterStill, command: command)
        } else if case .watch = command {
            result = await letThemRead(command: command)
        } else if case .mark(let mark) = command {
            result = await draw(mark, frame: frame, command: command)
        } else if case .erase(let numbers) = command {
            result = erase(numbers, command: command)
        } else if case .menu(let path) = command {
            result = await chooseInMenu(path, command: command, checked: checked)
        } else if case .place(let app, let window, let area) = command {
            result = await placeWindow(of: app, window: window, in: area, frame: frame, command: command)
        } else {
            if command.isInput {
                await finishReading()
                phase = .acting
                overlay.isThinking = false
                takeMouse()
                // Keys and clicks must reach the user's app, never Pilot's own windows.
                if !showsTextField { releaseKeyboard() }
                capsuleWindow?.ignoresMouseEvents = true
                await settleAfterPreviousAction()
                takeover.arm()
            }
            executor.frame = frame
            executor.scene = nil
            executor.smartWait = { [weak self] ms in await self?.waitForScreen(upTo: ms) }
            executor.safetyChecksEnabled = settings.safetyPauses && checked
            input.clickModifiers = modifiers
            let started = Date()
            if case .type(let text, nil) = command, await isUnseen(text) {
                result = await typeUnseen(text, in: frame)
                result.command = command
            } else {
                result = await executor.execute(command)
            }
            switch command {
            case .click: isBlind = false
            case .key(let keys) where PilotBlindKeys.movesBlindly(keys): isBlind = await Task.detached(priority: .userInitiated) { PilotAccessibility.focusIsText() != true }.value
            default: break
            }
            input.clickModifiers = []
            executor.safetyChecksEnabled = settings.safetyPauses
            if command.isInput {
                takeover.disarm()
                updateCapsuleHitArea()
                lastInputAt = started
                if case .click = command { lastClickAt = Date() } else { lastClickAt = nil }
            }
        }
        result.evidence = lastWaitEnd
        result.milliseconds = Int(Date().timeIntervalSince(began) * 1000)
        if command.isInput || { switch command { case .open, .menu, .place: true; default: false } }() {
            runActions.append((result.succeeded ? "" : "(failed) ") + Self.historyText(command))
            trials?.note(.action(command.summary, worked: result.succeeded, began: began, ended: Date()))
        }
        let (text, key) = PilotSessionRecorder.describe(command, scene: PilotScene(appName: "", elements: []), frame: frame)
        recorder?.action(text, result: result, key: key)
        return result
    }

    /// Typing or pasting right after ⌘A, in an app where Skyfall typed the user's own words in the last
    /// 20 minutes, replaces what they said. Dictated into a chat box, a line was lost that way (18 December
    /// 2026). Held back once in a request, with the reason; done again, it's taken as meant.
    private func replacesUserWords(_ command: PilotCommand) -> String? {
        switch command {
        case .key(let keys):
            let pressed = keys.lowercased().split(separator: " ")
            if pressed.contains("cmd+a") { selectedAllAt = Date() } else if !pressed.allSatisfy({ $0.hasPrefix("cmd+") }) { selectedAllAt = nil }
            return nil
        case .click, .drag: selectedAllAt = nil; return nil
        case .type, .paste: break
        default: return nil
        }
        defer { selectedAllAt = nil }
        guard !replaceRefused, let selectedAllAt, Date().timeIntervalSince(selectedAllAt) < 5,
              let pid = PilotWindows.frontApp?.processIdentifier, let wrote = userWordsIn[pid], Date().timeIntervalSince(wrote) < 1200 else { return nil }
        replaceRefused = true
        return "Not done: everything is selected in a box that holds words the user dictated, and this would replace them. Click at the end of their text and add to it instead, unless they asked for it to be replaced."
    }

    /// Whether this would send, post or pay for something. Nothing Pilot does may do that unless the
    /// user said so, whatever the model thinks.
    private func wouldSend(_ command: PilotCommand, in frame: PilotEncodedFrame) async -> Bool {
        switch command {
        case .type(let text, _), .paste(let text, _):
            hasTyped = true
            guard text.contains("\n") else { return false }
            let field = await PilotFields.current()
            return field?.isArea == true && Self.returnSends(in: field, app: PilotWindows.frontApp?.bundleIdentifier)
        case .key(let keys):
            // Goes before any model has a say.
            if PilotBlindKeys.mayPress(keys, isBlind: isBlind, hasTyped: hasTyped) { return true }
            let last = keys.lowercased().split(separator: " ").last.map(String.init) ?? ""
            guard last.hasSuffix("return") || last.hasSuffix("enter"), !last.contains("shift") else { return false }
            let field = await PilotFields.current()
            // One line is for searching and signing in. Several lines are for messages.
            if let field { return field.isArea && Self.returnSends(in: field, app: PilotWindows.frontApp?.bundleIdentifier) }
            return hasTyped && Self.frontAppIsBrowser ? await jev?.wouldSend(at: nil) ?? false : false
        case .click(.point(let spot)?, .left, _):
            let point = frame.screenPoint(fromImagePoint: spot)
            if let label = PilotAccessibility.elementLabel(at: point)?.label, !label.isEmpty, label.count <= 40 { if PilotSafety.sends(label) { return true } }
            return false
        case .menu(let path): return path.last.map(PilotSafety.sends) ?? false
        default: return false
        }
    }

    /// Whether `text` would be typed without knowing into what.
    private func isUnseen(_ text: String) async -> Bool {
        if await PilotFields.isSilent() { return true }
        // Known to be a button: a space or Return in the text would press it.
        guard text.contains(where: \.isWhitespace) else { return false }
        return await Task.detached(priority: .userInitiated) { PilotAccessibility.focusIsButton() }.value
    }

    private func typeUnseen(_ text: String, in frame: PilotEncodedFrame) async -> PilotCommandResult {
        var result = PilotCommandResult(command: .type(text, into: nil), succeeded: true, detail: nil, milliseconds: 0)
        for step in PilotBlindKeys.steps(for: text, isBlind: isBlind) {
            switch step {
            case .tab:
                result = await executor.execute(.key("tab"))
                isBlind = true
            case .paste(let words): result = await executor.execute(.paste(words, into: nil))
            case .type(let words):
                if let clicked = lastClickAt, Date().timeIntervalSince(clicked) < 1.2, (3...80).contains(words.count) {
                    result = await typeAfterClick(words, clicked: clicked, goes: text.hasSuffix("\n"))
                } else { result = await executor.execute(.type(words, into: nil)) }
            case .goes:
                hasTyped = true
                if !maySend, isBlind ? true : await wouldSend(.key("return"), in: frame) {
                    recorder?.note("Typed, but Return wasn't pressed: nobody asked for anything to be sent.")
                    return PilotCommandResult(command: .type(text, into: nil), succeeded: true, detail: "Typed it, but didn't press Return: that could send it, and the user hasn't asked for that", milliseconds: 0)
                }
                result = await executor.execute(.key("return"))
            }
            guard result.succeeded, !Task.isCancelled else { return result }
        }
        return result
    }

    /// On many sites a click on the search field opens a bigger one over it, half a second later, and what's
    /// typed until then is lost. So where the app doesn't tell, what's typed has to be there afterwards.
    private func typeAfterClick(_ words: String, clicked: Date, goes: Bool) async -> PilotCommandResult {
        var result = await executor.execute(.type(words, into: nil))
        guard result.succeeded else { return result }
        let opens: CGFloat = 0.12
        while Date().timeIntervalSince(clicked) < (goes ? 1.0 : 0.6), !capture.hasChangedMuch(since: clicked, share: opens), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(25)) }
        guard capture.hasChangedMuch(since: clicked, share: opens) else { return result }
        await capture.waitUntilSettled(quiet: .milliseconds(120), timeout: .milliseconds(700))
        guard let window = frontNow(), !Task.isCancelled else { return result }
        let wanted = Self.squeezed(String(words.prefix(24)))
        if !(await PilotAccessibility.recognizeText(in: window, maxResults: 200).contains { Self.squeezed($0.label).contains(wanted) }), !Task.isCancelled {
            recorder?.note("The field was swapped for another while typing, so it's typed again.")
            _ = await executor.execute(.key("cmd+a"))
            result = await executor.execute(.type(words, into: nil))
        }
        return result
    }

    /// Gets ready to do something the user can watch, outside the executor. Drawing over the screen
    /// needs no mouse, so it leaves the user theirs.
    private func beginShowing(takesMouse: Bool = true) async {
        phase = .acting
        overlay.isThinking = false
        if takesMouse { takeMouse() }
        if !showsTextField { releaseKeyboard() }
        await settleAfterPreviousAction()
    }

    /// Chooses a menu item by name, the way a person does: opens the menu and clicks the item.
    private func chooseInMenu(_ path: [String], command: PilotCommand, checked: Bool) async -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: 0) }
        guard let app = PilotWindows.frontApp, app.processIdentifier != getpid() else { return result(false, "No app is in front.") }
        await beginShowing()
        let pid = app.processIdentifier
        switch await Task.detached(priority: .userInitiated, operation: { PilotMenus.locate(path, in: pid) }).value {
        case .failure(let why): return result(false, why.reason)
        case .success(let trail):
            guard let item = trail.last else { return result(false, "That menu item couldn't be found.") }
            if settings.safetyPauses, checked, let reason = PilotSafety.reason(for: .menu([item.title]), targetLabel: nil, appName: app.localizedName, bundleID: app.bundleIdentifier) {
                guard await confirm(reason, seconds: settings.confirmationSeconds) else { return result(false, "stopped by the user at the safety pause") }
            }
            lastInputAt = Date()
            // An item ending in "…" opens a window or a sheet: what comes next waits for it. Keys sent
            // straight after Import > Media… went nowhere, as the dialog wasn't up yet (19 December 2026).
            let opensWindow = item.title.hasSuffix("…") || item.title.hasSuffix("...")
            let windowsBefore = opensWindow ? PilotWindows.list().count : 0, titleBefore = opensWindow ? PilotWindows.frontWindowTitle() : nil
            do {
                if try await !clickThroughMenus(trail) {
                    // A menu that can't be clicked through can still be told what to do.
                    let (ok, detail) = await Task.detached(priority: .userInitiated) { PilotMenus.choose(item) }.value
                    recorder?.note("Chose “\(item.title)” without the mouse.")
                    if PilotWindows.menuIsOpen { try? await input.press("escape") }
                    guard ok else { return result(false, detail) }
                }
            } catch {
                // Stopped halfway: don't leave a menu hanging open.
                if PilotWindows.menuIsOpen { await Task { try? await self.input.press("escape") }.value }
                return result(false, "interrupted")
            }
            if opensWindow {
                let deadline = Date().addingTimeInterval(4)
                while Date() < deadline, PilotWindows.list().count == windowsBefore, PilotWindows.frontWindowTitle() == titleBefore {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if PilotWindows.list().count == windowsBefore, PilotWindows.frontWindowTitle() == titleBefore {
                    return result(true, "OK, but no new window has opened yet: look before typing into it.")
                }
            }
            return result(true, item.ticked ? "OK. It had a tick before, so if it's a switch it's off now." : nil)
        }
    }

    /// Clicks each menu on the way to the item, then the item. false if one of them can't be reached
    /// with the mouse; nothing has been chosen then.
    private func clickThroughMenus(_ trail: [PilotMenuItem]) async throws -> Bool {
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        capsuleWindow?.ignoresMouseEvents = true
        takeover.arm()
        defer {
            takeover.disarm()
            updateCapsuleHitArea()
        }
        for (depth, item) in trail.enumerated() {
            // A menu takes a moment to open, and only then does what's in it have a place.
            let deadline = Date().addingTimeInterval(0.5)
            var place: CGRect?
            repeat {
                let frame = await Task.detached(priority: .userInitiated) { item.frame }.value
                if let frame, display.contains(CGPoint(x: frame.midX, y: frame.midY)), depth == 0 || PilotWindows.menuIsOpen { place = frame; break }
                // The menu bar is always there, so waiting for it is no use: it's hidden.
                if depth == 0 { break }
                try await Task.sleep(for: .milliseconds(30))
            } while Date() < deadline
            guard let place else { return false }
            // The pill floats at the top, and mustn't be in the way.
            try await input.click(at: CGPoint(x: min(place.midX, place.minX + 60), y: place.midY))
        }
        // The item has been clicked. Whatever is still open is something else, or closing slowly:
        // choosing it again would undo it, or do it twice.
        if await !waitUntil(timeout: .milliseconds(700), { !PilotWindows.menuIsOpen }), let last = trail.last,
           await Task.detached(priority: .userInitiated, operation: { last.frame }).value != nil { return false }
        return true
    }

    /// Moves and sizes a window the way a person does: by its title bar, then by its corner, with
    /// the cursor on it all the way. It's the window that's told where to go and the cursor that
    /// keeps up, so nothing in the title bar can be grabbed by mistake and it ends up exactly there.
    private func placeWindow(of name: String, window: String?, in area: CGRect, frame: PilotEncodedFrame, command: PilotCommand) async -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: 0) }
        await beginShowing()
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.localizedName != nil }
        guard let match = PilotInstalledApps.match(name, among: running.compactMap(\.localizedName)), let app = running.first(where: { $0.localizedName == match }) else {
            return result(false, "“\(name)” isn't running. `open` it first.")
        }
        let pid = app.processIdentifier, shown = PilotWindows.list().filter { $0.pid == pid }
        let inTheMiddle = shown.filter { !$0.putAside }
        let isThere = window.map { title in inTheMiddle.contains { $0.title.localizedCaseInsensitiveContains(title) } } ?? !inTheMiddle.isEmpty
        if !isThere, shown.contains(where: \.putAside), await !bringIntoStage(pid, window: window) {
            return result(false, "Stage Manager has that window aside, and it didn't come in next to the others. Drag its thumbnail into the middle, then try again.")
        }
        app.unhide()
        // In points on the display, kept inside the part that windows can fill.
        let a = frame.screenPoint(fromImagePoint: area.origin), b = frame.screenPoint(fromImagePoint: CGPoint(x: area.maxX, y: area.maxY))
        let wanted = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), usable = wanted.intersection(usableArea)
        let target = usable.isNull ? wanted : usable
        lastInputAt = Date()
        switch await asking(pid, { PilotArranger.hold(pid, window: window) }) {
        case .failure(let why): return result(false, why.reason)
        case .success(let held):
            do {
                if input.pointerSpeed > 0 { try await carry(held, of: pid, to: target) }
            } catch {
                return result(false, "interrupted")
            }
            // A window that's just come in may not take it the first time.
            var settled = await asking(pid) { PilotArranger.settle(held, in: target) }
            if settled == nil {
                try? await Task.sleep(for: .milliseconds(300))
                if case .success(let again) = await asking(pid, { PilotArranger.hold(pid, window: window) }) { settled = await asking(pid) { PilotArranger.settle(again, in: target) } }
            }
            guard let place = settled else {
                return result(false, "That window doesn't let itself be moved.")
            }
            lastInputAt = Date()
            let corners = PilotArranger.corners(PilotGeometry.imageRect(fromScreenRect: place, imageSize: frame.pixelSize, displayBounds: frame.displayBounds))
            let off = abs(place.width - target.width) > 12 || abs(place.height - target.height) > 12 || abs(place.minX - target.minX) > 12 || abs(place.minY - target.minY) > 12
            return result(true, off ? "It ended up at \(corners), as near as that window goes." : "OK, it's at \(corners).")
        }
    }

    /// Stage Manager has the app's windows aside, as thumbnails at the edge. Brings them in next to
    /// the windows in the middle, as a person does: a click on the thumbnail with ⇧ held, or else by
    /// dragging it in. Whether they're all there together now.
    func bringIntoStage(_ pid: pid_t, window title: String? = nil) async -> Bool {
        let staying = Set(PilotWindows.list().filter { !$0.putAside && $0.pid != pid }.map(\.pid))
        func isIn(_ app: pid_t) -> Bool {
            PilotWindows.list().contains { $0.pid == app && !$0.putAside && (app != pid || title.map($0.title.localizedCaseInsensitiveContains) ?? true) }
        }
        func allIn() -> Bool { isIn(pid) && staying.allSatisfy(isIn) }
        // The one asked for if it can be seen, or else another of the app's: the edge only has room for a few,
        // and the one asked for may show once that's in.
        func thumbnail(of app: pid_t) -> CGPoint? {
            let aside = PilotWindows.list().filter(\.putAside), its = aside.filter { $0.pid == app }
            guard let chosen = (app == pid ? title.flatMap { title in its.first { $0.title.localizedCaseInsensitiveContains(title) } } : nil) ?? its.first else { return nil }
            return Self.uncovered(chosen, under: aside)
        }
        let began = Date(), middle = CGPoint(x: usableArea.midX, y: usableArea.midY)
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        // A thumbnail can be clicked while it's on the screen and nothing covers it. A window over the edge hides
        // them, and the pointer against that edge shows them again, as for a person.
        func shown(_ app: pid_t, reveal: Bool) async -> CGPoint? {
            func now() -> CGPoint? { thumbnail(of: app).flatMap { display.contains($0) && PilotWindows.showsThumbnail(at: $0) ? $0 : nil } }
            if let spot = now() { return spot }
            guard reveal, let spot = thumbnail(of: app) else { return nil }
            let edge = spot.x < display.midX ? display.minX : display.maxX - 1
            try? await input.hover(at: CGPoint(x: edge + (spot.x < display.midX ? 8 : -8), y: spot.y))
            try? await input.hover(at: CGPoint(x: edge, y: spot.y))
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(50))
                if let spot = now() { return spot }
            }
            onLook?("hidden at the edge: " + PilotWindows.describe(at: thumbnail(of: app) ?? spot))
            return nil
        }
        func shiftClick(_ app: pid_t, reveal: Bool = true) async -> Bool {
            guard let spot = await shown(app, reveal: reveal) else { return false }
            try? await input.click(at: spot, holding: .maskShift)
            lastInputAt = Date()
            return await waitUntil(timeout: .milliseconds(1200)) { isIn(app) }
        }
        func note(_ how: String) { recorder?.note("Stage Manager: \(how), \(Int(Date().timeIntervalSince(began) * 1000)) ms. Windows: " + PilotWindows.list().map { "\($0.app) “\($0.title.prefix(16))”\($0.putAside ? " (aside)" : "")" }.joined(separator: ", ")) }
        releaseKeyboard()
        if await shiftClick(pid) {
            if staying.allSatisfy(isIn) { note("⇧-click brought it in"); return true }
            // The click swapped them instead: the ones that were there come back the same way.
            for app in staying where !isIn(app) { _ = await shiftClick(app) }
            if allIn() { note("⇧-click swapped them; they came back the same way"); return true }
        } else if !isIn(pid), thumbnail(of: pid) != nil, await shiftClick(pid, reveal: false), allIn() {
            // Another of the app's windows came in first, and now the one asked for shows.
            note("⇧-click brought it in the second time"); return true
        }
        // The edge stays hidden: the window comes forward on its own, and the others are brought in next to it.
        if !isIn(pid) {
            _ = await asking(pid) { if case .success = PilotArranger.hold(pid, window: title) { true } else { false } }
            NSRunningApplication(processIdentifier: pid)?.activate()
            _ = await waitUntil(timeout: .milliseconds(1500)) { isIn(pid) }
        }
        for app in staying where !isIn(app) {
            if await shiftClick(app) { continue }
            if let from = await shown(app, reveal: false) {
                try? await input.drag(along: [from, middle])
                lastInputAt = Date()
                _ = await waitUntil(timeout: .milliseconds(1500)) { isIn(app) }
            }
        }
        let came = allIn()
        note(came ? "brought forward, then the others in next to it" : "it didn't come in")
        return came
    }

    /// A spot on a thumbnail that the ones in front of it don't cover. `all` is front first.
    nonisolated static func uncovered(_ window: PilotWindowInfo, under all: [PilotWindowInfo]) -> CGPoint {
        let front = all.prefix { $0 != window }.map(\.bounds)
        let box = window.bounds
        for y in [0.5, 0.35, 0.65, 0.2, 0.8, 0.08, 0.92] { for x in [0.5, 0.35, 0.65, 0.2, 0.8, 0.08, 0.92] {
            let spot = CGPoint(x: box.minX + box.width * x, y: box.minY + box.height * y)
            if !front.contains(where: { $0.contains(spot) }) { return spot }
        } }
        return CGPoint(x: box.midX, y: box.midY)
    }

    /// Asks an app something without holding up the screen. Skyfall's own windows can only be asked
    /// on the main thread: anything else crashes it.
    private func asking<Answer: Sendable>(_ pid: pid_t, _ question: @escaping @Sendable () -> Answer) async -> Answer {
        pid == getpid() ? question() : await Task.detached(priority: .userInitiated, operation: question).value
    }

    private func carry(_ window: PilotArranger.Held, of pid: pid_t, to target: CGRect) async throws {
        let clock = ContinuousClock()
        for leg in PilotArranger.legs(from: window.frame, to: target) {
            try await input.move(to: leg.hand(on: leg.from))
            let began = clock.now
            var t = 0.0, steps = 0
            while t < 1 {
                try Task.checkCancellation()
                t = min(1, Double((clock.now - began).milliseconds) / 1000 / leg.seconds)
                let frame = leg.frame(at: t)
                input.follow(to: leg.hand(on: frame))
                // An app that's slow to draw itself gets fewer steps, not a longer wait.
                await asking(pid) { PilotArranger.carry(window, by: leg, to: frame) }
                steps += 1
                try await Task.sleep(for: .milliseconds(8))
            }
            recorder?.note("\(leg.grip == .title ? "Moved" : "Sized") the window in \(steps) steps, \((clock.now - began).milliseconds) ms.")
        }
    }

    /// Opens an app with the system's search, and an address by typing it in a new tab, so the user
    /// sees it happen. Where that can't be done it's opened directly.
    private func open(_ target: String, command: PilotCommand) async -> PilotCommandResult {
        await beginShowing()
        if let app = PilotInstalledApps.match(target, among: PilotInstalledApps.all().keys) {
            lastInputAt = Date()
            // One that's open already comes forward at once, as when its Dock icon is clicked.
            let isOpen = NSWorkspace.shared.runningApplications.contains { $0.localizedName?.lowercased() == app.lowercased() && $0.activationPolicy == .regular }
            return isOpen ? await openDirectly(app, command: command) : await openLikeAPerson(app, command: command)
        }
        if let address = PilotInstalledApps.webAddress(target) {
            lastInputAt = Date()
            return await openSite(address, command: command)
        }
        return await openDirectly(target, command: command)
    }

    /// A site in a browser window of its own: ⌘N, then its address, as a person does.
    private func openWindow(_ target: String, command: PilotCommand) async -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String?) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: 0) }
        await beginShowing()
        guard let asked = PilotInstalledApps.webAddress(target) else { return result(false, "That isn't a web address. Apps are opened without `new_window`.") }
        var address = asked, note: String?
        if !Self.isFrontPage(asked), await !wasGiven(asked), let host = asked.host(), let front = URL(string: "\(asked.scheme ?? "https")://\(host)") {
            address = front
            note = "Opened the site's front page instead: nobody gave the rest of that address. Find the way from here with its own search and links."
        }
        lastInputAt = Date()
        let opened = await goToAddressLikeAPerson(address.absoluteString, newTab: false, newWindow: true, command: command)
        return note == nil || !opened.succeeded ? opened : result(true, note)
    }

    /// Goes to a site as someone does who likes their browser tidy: to the tab that has it, or else in a
    /// tab with nothing in it, or else in a new one.
    private func openSite(_ asked: URL, command: PilotCommand) async -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String?) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: 0) }
        var address = asked, note: String?
        if !Self.isFrontPage(asked), await !wasGiven(asked), let host = asked.host(), let front = URL(string: "\(asked.scheme ?? "https")://\(host)") {
            address = front
            note = "Opened the site's front page instead: nobody gave the rest of that address. Find the way from here with its own search and links."
        }
        guard let browser = PilotDefaultApps.browserURL, let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL == browser && $0.activationPolicy == .regular }) else {
            return await openDirectly(address.absoluteString, command: command)
        }
        let pid = app.processIdentifier, host = address.host() ?? ""
        let isFront = PilotWindows.frontApp?.processIdentifier == pid, title = isFront ? PilotWindows.frontWindowTitle() ?? "" : ""
        let isThere = isFront && PilotTabs.isOn(host, title)
        // Shown in a window of its own already: that window comes forward, as a person clicks on it.
        if !isThere, let window = PilotWindows.list().first(where: { $0.pid == pid && !$0.putAside && PilotTabs.isOn(host, $0.title) }) {
            let named = String(window.title.prefix(24))
            let raised = await asking(pid) { if case .success = PilotArranger.hold(pid, window: named) { true } else { false } }
            if raised {
                app.activate()
                if await waitUntil(timeout: .milliseconds(1200), { PilotWindows.frontApp?.processIdentifier == pid && PilotWindows.frontWindowTitle().map { PilotTabs.isSame($0, window.title) } == true }) {
                    return result(true, "that site was open in a window of its own already, so that window is in front now")
                }
            }
        }
        if !isThere, Self.isFrontPage(address) {
            let tabs = await Task.detached(priority: .userInitiated) { PilotTabs.list(in: pid) }.value
            if let tab = tabs.last(where: { PilotTabs.isOn(host, $0.title) }), await choose(tab, of: app) {
                return result(true, "that site was open in a tab already, so you're in that tab now. It may not be on its front page")
            }
        }
        guard isFront else {
            let opened = await openDirectly(address.absoluteString, command: command)
            return note == nil || !opened.succeeded ? opened : result(true, note)
        }
        let isBlank = PilotAccessibility.titleLooksLoading(title)
        let opened = await goToAddressLikeAPerson(address.absoluteString, newTab: !isThere && !isBlank, command: command)
        return note == nil || !opened.succeeded ? opened : result(true, note)
    }

    static func isFrontPage(_ address: URL) -> Bool { ["", "/"].contains(address.path()) && (address.query() ?? "").isEmpty && (address.fragment() ?? "").isEmpty }

    /// Whether the part after the site's name comes from the user or from what's on screen, and isn't
    /// made up.
    private func wasGiven(_ address: URL) async -> Bool {
        let rest = Self.rest(of: address)
        if Self.squeezed(workspace.userRequest).contains(rest) { return true }
        guard let window = try? await frontWindow() else { return false }
        return await PilotAccessibility.recognizeText(in: window, maxResults: 300).contains { Self.squeezed($0.label).contains(rest) }
    }

    static func rest(of address: URL) -> String {
        let whole = address.path() + (address.query().map { "?" + $0 } ?? "")
        return squeezed(whole.hasSuffix("/") ? String(whole.dropLast()) : whole)
    }

    /// "example.com slash prices" and "example.com/prices" are the same.
    static func squeezed(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: " forward slash ", with: "/").replacingOccurrences(of: " slash ", with: "/").filter { !$0.isWhitespace }
    }

    /// Clicks a tab, and sees whether it has come to the front.
    private func choose(_ tab: PilotTabs.Tab, of app: NSRunningApplication) async -> Bool {
        if PilotWindows.frontApp?.processIdentifier != app.processIdentifier {
            app.activate()
            guard await waitForFront(app.localizedName ?? "", timeout: .milliseconds(1500)) else { return false }
            await capture.waitUntilSettled(quiet: .milliseconds(150), timeout: .milliseconds(800))
        }
        let pid = app.processIdentifier
        // Where it is now: the window may just have slid in.
        guard let now = await Task.detached(priority: .userInitiated, operation: { PilotTabs.list(in: pid) }).value.last(where: { $0.title == tab.title }),
              let window = PilotWindows.frontArea(), window.contains(CGPoint(x: now.frame.midX, y: now.frame.midY)) else { return false }
        releaseKeyboard()
        // Near its beginning: the far end often has a button to close it.
        try? await input.click(at: CGPoint(x: now.frame.minX + min(now.frame.width / 2, 70), y: now.frame.midY))
        lastInputAt = Date()
        return await waitUntil(timeout: .milliseconds(900)) { PilotTabs.isSame(PilotWindows.frontWindowTitle() ?? "", now.title) }
    }

    /// Opens an app, but doesn't wait for it for ever: macOS may ask the user about it first.
    private static func launch(_ url: URL, _ configuration: NSWorkspace.OpenConfiguration, within limit: Duration) async throws -> NSRunningApplication? {
        let opening = Task { try await NSWorkspace.shared.openApplication(at: url, configuration: configuration) }
        let clock = ContinuousClock(), deadline = clock.now + limit
        var done = false
        let watching = Task { defer { done = true }; return try await opening.value }
        while !done, clock.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
        return done ? try await watching.value : nil
    }

    /// Opens an app or a web address straight away, and waits until it's really in front.
    private func openDirectly(_ target: String, command: PilotCommand) async -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String? = nil) -> PilotCommandResult {
            PilotCommandResult(command: command, succeeded: ok, detail: detail, milliseconds: 0)
        }
        phase = .acting
        overlay.isThinking = false
        releaseKeyboard()
        let apps = PilotInstalledApps.all()
        let name = PilotInstalledApps.match(target, among: apps.keys)
        let app: URL
        if let name, let url = apps[name] {
            app = url
            let wasRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL == url }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            lastInputAt = Date()
            do {
                guard let opened = try await Self.launch(url, configuration, within: .seconds(6)) else {
                    return result(false, "It hasn't opened yet: macOS may be asking something about it on screen. Look at what it says.")
                }
                opened.unhide()
                if !wasRunning { launchedApps.insert(opened) }
            } catch {
                return result(false, error.localizedDescription)
            }
        } else if let address = PilotInstalledApps.webAddress(target), let browser = PilotDefaultApps.browserURL {
            app = browser
            lastInputAt = Date()
            navigationTitleBefore = PilotWindows.frontWindowTitle()
            navigationIsAddress = true
            lastNavigationAt = Date()
            guard NSWorkspace.shared.open(address) else { return result(false, "That address couldn't be opened.") }
        } else {
            return result(false, "There's no app called “\(target)”. Use a name from the list of installed apps, or a web address.")
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !Task.isCancelled {
            if PilotWindows.frontApp?.bundleURL?.standardizedFileURL == app.standardizedFileURL { return result(true) }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return result(true, "Opened, but it isn't in front yet.")
    }
}

// MARK: - Presenter

extension PilotController: PilotPresenting {
    func showBubble(_ full: String, near point: CGPoint?) {
        // Read at a glance: the whole of it is in the session log.
        let text = PilotReply.brief(full)
        if text != full { sessionLog?.write("Reply in full: \(full)") }
        if let point {
            recorder?.note("Bubble: \(text)")
            presentBubble(placedBubble(text, near: point))
        } else {
            showCapsuleBubble(text)
        }
        overlay.isActive = overlay.isActive || isRunning
        appendLog("said: \(text)")
        speakIfWanted(text)
    }

    func showNote(_ text: String) {
        status = text
    }

    func draw(_ shape: PilotScreenShape, label: String?) {
        overlay.drawings.append(.init(shape: shape, label: label, start: Date()))
        if overlay.drawings.count > 24 { overlay.drawings.removeFirst() }
        overlay.isActive = true
        startDrawingHover()
    }

    func clearDrawings() {
        for batch in calloutBatches { batch.drop([]) }
        overlay.drawings.removeAll()
        stopDrawingHover()
    }

    /// What's drawn by number, for Claude.
    var drawnList: [PilotDrawn] {
        let shown = overlay.drawings.filter { $0.number > 0 }
        let numbers = Set(shown.map(\.number))
        // Those still being found or laid out are listed too, so they aren't asked for again (19 December 2026).
        let coming = pendingDrawings.values.map(\.drawn).filter { !numbers.contains($0.number) }.sorted { $0.number < $1.number }
        return shown.map { PilotDrawn(number: $0.number, kind: $0.kind ?? .ring, about: $0.about, text: $0.label) } + coming
    }

    /// Draws over the screen to show something. What it's about is found by name when it's named, which
    /// is more exact than a place Claude reads off a picture.
    private func draw(_ mark: PilotAnnotation, frame: PilotEncodedFrame, command: PilotCommand) async -> PilotCommandResult {
        let started = Date()
        func result(_ ok: Bool, _ detail: String) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(started) * 1000)) }
        await beginShowing(takesMouse: false)
        let replacing = mark.replaces.flatMap { number in overlay.drawings.contains { $0.number == number } ? number : nil }
        if !overlay.drawings.contains(where: { $0.number > 0 }), pendingDrawings.isEmpty { nextDrawingNumber = 1 }
        let number = replacing ?? nextDrawingNumber
        if replacing == nil { nextDrawingNumber += 1 }
        if mark.kind == .callout { return drawCallout(mark, frame: frame, number: number, replacing: replacing, started: started, command: command) }
        // Something named is looked for while the rest of the reply goes on, so a dozen labels are found
        // at once instead of one after another (12 took 10.4 s, 18 December 2026).
        if let what = mark.what, let jev {
            let id = UUID()
            let task = Task { @MainActor [weak self] () -> String? in
                let found = try? await jev.locate(what)
                guard let self else { return nil }
                defer { self.pendingDrawings[id] = nil }
                guard !Task.isCancelled else { return nil }
                var why: String?
                if let thing = found ?? mark.area.map({ self.points(of: $0, in: frame) }) {
                    why = self.place(mark, around: thing, about: "“\(what)”", number: number, replacing: replacing, frame: frame, started: started).map { "#\(number) “\(what)”: \($0)" }
                } else {
                    why = "#\(number) “\(what)”"
                }
                if let why { self.drawingFailures.append(why) }
                return why
            }
            let words = [.label, .note, .list].contains(mark.kind) ? mark.text : nil
            pendingDrawings[id] = (number, PilotDrawn(number: number, kind: mark.kind, about: "“\(what)”", text: words, placing: true), task)
            return result(true, "Drawing as #\(number), as soon as “\(what)” is found.")
        }
        let thing = mark.area.map { points(of: $0, in: frame) }
        let about = mark.about ?? (mark.area.map { "the place \(PilotArranger.corners($0))" } ?? "")
        if let why = place(mark, around: thing, about: about, number: number, replacing: replacing, frame: frame, started: started) {
            if replacing == nil, nextDrawingNumber == number + 1 { nextDrawingNumber = number }
            return result(false, why)
        }
        return result(true, "Drawn as #\(number).")
    }

    private func points(of r: CGRect, in frame: PilotEncodedFrame) -> CGRect {
        let a = frame.screenPoint(fromImagePoint: r.origin), b = frame.screenPoint(fromImagePoint: CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// Waits for drawings still being aimed, and says which couldn't be drawn.
    func drawingsSettled() async -> [String] {
        closeCallouts()
        for pending in pendingDrawings.values { _ = await pending.task.value }
        defer { drawingFailures = [] }
        return drawingFailures
    }

    /// Puts a drawing on the screen. Returns why not, when it can't be.
    private func place(_ mark: PilotAnnotation, around thing: CGRect?, about: String, number: Int, replacing: Int?, frame: PilotEncodedFrame, started: Date) -> String? {
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        var about = about
        let taken = overlay.drawings.filter { $0.number != number }.map { PilotLayout.hitRect(for: $0.shape, label: $0.label) }
        var shape: PilotScreenShape
        var leader: PilotLeader?
        switch mark.kind {
        case .ring, .box:
            guard let thing else { return "Say what it goes around." }
            shape = mark.kind == .ring ? .ring(PilotMarkLayout.ring(around: thing)) : .box(PilotMarkLayout.box(around: thing))
        case .arrow:
            let target = thing ?? mark.to.map { spot in let p = frame.screenPoint(fromImagePoint: spot); return CGRect(x: p.x - 1, y: p.y - 1, width: 2, height: 2) }
            guard let target else { return "Say what it points at." }
            let from = mark.from.map { frame.screenPoint(fromImagePoint: $0) } ?? PilotMarkLayout.start(towards: target, on: display)
            shape = .arrow(from: from, to: PilotMarkLayout.tip(from: from, to: target))
            if about.isEmpty { about = "a spot" }
        case .line:
            guard let from = mark.from, let to = mark.to else { return "A line needs `from` and `to`." }
            shape = .line(from: frame.screenPoint(fromImagePoint: from), to: frame.screenPoint(fromImagePoint: to))
            if about.isEmpty { about = "a spot" }
        case .label, .note:
            guard let text = mark.text, let thing else { return "Say what it's about, or where it goes." }
            let isLabel = mark.kind == .label
            let size = PilotMarkLayout.cardSize(text, fontSize: isLabel ? PilotMarkLayout.labelFont : PilotMarkLayout.noteFont, maxWidth: isLabel ? 260 : 340)
            // A note given only a place goes there; anything about a thing goes beside it.
            if mark.what == nil, !isLabel, thing.width >= size.width * 0.6 {
                shape = .card(PilotMarkLayout.place(size, beside: CGRect(x: thing.minX, y: thing.minY, width: 1, height: size.height), on: display, avoiding: [], sides: [.right]).offsetBy(dx: -PilotMarkLayout.gap, dy: 0))
            } else {
                shape = .card(PilotMarkLayout.place(size, beside: thing, on: display, avoiding: taken, sides: isLabel ? [.above, .below, .right, .left] : [.right, .left, .below, .above]))
            }
        case .callout:
            // Callouts are laid out in groups (`layOutCallouts`); this is one on its own.
            guard let text = mark.text, let thing else { return "Say what it's about." }
            let window = PilotWindows.list().first { !$0.putAside && $0.bounds.contains(CGPoint(x: thing.midX, y: thing.midY)) }?.bounds ?? thing
            let placed = PilotMarkLayout.callout(text, for: thing, window: window, on: usableArea.intersection(display), avoiding: taken)
            shape = .card(placed.card)
            leader = placed.leader
        case .list:
            let size = PilotMarkLayout.listSize(title: mark.text, items: mark.items)
            let place: CGRect
            if let thing, mark.what != nil {
                place = PilotMarkLayout.place(size, beside: thing, on: display, avoiding: taken)
            } else if let thing {
                place = PilotMarkLayout.place(size, beside: CGRect(x: thing.minX, y: thing.minY, width: 1, height: size.height), on: display, avoiding: [], sides: [.right]).offsetBy(dx: -PilotMarkLayout.gap, dy: 0)
            } else {
                let room = usableArea.insetBy(dx: 24, dy: 24)
                place = PilotMarkLayout.place(size, beside: CGRect(x: room.maxX - size.width - PilotMarkLayout.gap - 1, y: room.minY, width: 1, height: size.height), on: display, avoiding: taken, sides: [.right])
            }
            shape = .list(place, items: mark.items, ticked: mark.ticked)
        }
        let kept = [.label, .note, .list, .callout].contains(mark.kind) ? mark.text : nil
        var drawing = PilotOverlayModel.Drawing(shape: shape, label: kept, start: Date(), number: number, ink: mark.ink, about: about, kind: mark.kind)
        drawing.leader = leader
        if mark.kind == .callout { drawing.thing = thing }
        if let index = overlay.drawings.firstIndex(where: { $0.number == number }) { overlay.drawings[index] = drawing } else { overlay.drawings.append(drawing) }
        if overlay.drawings.count > 30 { overlay.drawings.removeFirst() }
        startDrawingHover()
        let place = thing.map { " at " + PilotArranger.corners(pixels(of: $0)) } ?? ""
        recorder?.note("Drew #\(number) \(mark.kind.rawValue)\(place) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        return nil
    }

    /// A callout joins the others of this reply, to be laid out with them once their things are found:
    /// one at a time, labels bunched beside the window and lines crossed each other (19 December 2026).
    private func drawCallout(_ mark: PilotAnnotation, frame: PilotEncodedFrame, number: Int, replacing: Int?, started: Date, command: PilotCommand) -> PilotCommandResult {
        func result(_ ok: Bool, _ detail: String) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(started) * 1000)) }
        let area = mark.area.map { points(of: $0, in: frame) }, jev = self.jev
        guard let text = mark.text, !text.isEmpty, (mark.what != nil && jev != nil) || area != nil else {
            if replacing == nil, nextDrawingNumber == number + 1 { nextDrawingNumber = number }
            return result(false, "Say what it's about.")
        }
        let batch = openCallouts ?? startCallouts(frame: frame)
        let about = mark.what.map { "“\($0)”" } ?? mark.about ?? (mark.area.map { "the place \(PilotArranger.corners($0))" } ?? "")
        let found = Task { @MainActor [batch] () -> CGRect? in
            var thing = area
            if let what = mark.what, let jev, let spot = try? await jev.locate(what) { thing = spot }
            batch.found(number, thing)
            return thing
        }
        batch.add(.init(number: number, mark: mark, text: text, about: about, started: started, found: found))
        let id = UUID()
        let layout = batch.layout
        pendingDrawings[id] = (number, PilotDrawn(number: number, kind: .callout, about: about, text: text, placing: true), Task { @MainActor [weak self] in
            await layout?.value
            self?.pendingDrawings[id] = nil
            return nil
        })
        return result(true, mark.what.map { "Drawing as #\(number), as soon as “\($0)” is found." } ?? "Drawing as #\(number).")
    }

    /// A new group of callouts. It's laid out once the reply goes on to something else, or ends.
    private func startCallouts(frame: PilotEncodedFrame) -> PilotCalloutBatch {
        let batch = PilotCalloutBatch()
        let earlier = calloutBatches.compactMap(\.layout)
        openCallouts = batch
        calloutBatches.append(batch)
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        // The screen is looked at while the things are found: its controls, and where it's busy.
        let sight = Task { await self.calloutSight(on: display, frame: frame) }
        batch.layout = Task { @MainActor [weak self] in
            // Until the reply goes on to something else; or, should nothing say so, a while after the last one.
            while !batch.isClosed, !(batch.allLookedFor && Date().timeIntervalSince(batch.lastAdded) > 3), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
            }
            if self?.openCallouts === batch { self?.openCallouts = nil }
            for task in earlier { await task.value }
            // Every thing found, or those found soon after: one slower to find is laid out on its own when it is.
            let closed = Date()
            while !batch.allLookedFor, Date().timeIntervalSince(closed) < 1.5, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
            }
            let seen = await sight.value
            self?.layOutCallouts(batch.members.filter { batch.isLookedFor($0.number) }, of: batch, seen: seen)
            for member in batch.members where !batch.isLookedFor(member.number) {
                _ = await member.found.value
                self?.layOutCallouts([member], of: batch, seen: seen)
            }
            self?.calloutBatches.removeAll { $0 === batch }
        }
        return batch
    }

    /// The callouts of this reply are all asked for.
    private func closeCallouts() {
        openCallouts?.close()
        openCallouts = nil
    }

    /// What callouts are laid out around: the controls of the window in front, and how busy each part of
    /// the screen looks, from the live picture or else the last screenshot.
    private func calloutSight(on display: CGRect, frame: PilotEncodedFrame) async -> PilotCalloutSight {
        let capture = self.capture
        async let scene = PilotAccessibility.scan(displayBounds: display, budget: 0.25)
        let busy = await Task.detached(priority: .userInitiated) { () -> PilotBusyGrid? in
            if capture.isRunning, let live = capture.latestFrame() { return PilotBusyGrid.measure(live.image, covering: live.displayBounds) }
            guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return PilotBusyGrid.measure(image, covering: frame.displayBounds)
        }.value
        let controls = await scene.elements.filter { $0.source == .accessibility && $0.shortRole != "dock" }.map(\.frame)
        return PilotCalloutSight(controls: controls, busy: busy)
    }

    /// Puts callouts on the screen together, by the window their things are in. Those whose things
    /// weren't found are told, as for any drawing.
    private func layOutCallouts(_ members: [PilotCalloutBatch.Member], of batch: PilotCalloutBatch, seen: PilotCalloutSight) {
        var ready: [(member: PilotCalloutBatch.Member, thing: CGRect)] = []
        for member in members where !batch.isDropped(member.number) {
            if let thing = batch.thing(member.number) {
                ready.append((member, thing))
            } else {
                drawingFailures.append("#\(member.number) " + (member.mark.what.map { "“\($0)”" } ?? member.about))
            }
        }
        guard !ready.isEmpty else { return }
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        let room = usableArea.intersection(display)
        let numbers = Set(ready.map(\.member.number))
        let others = overlay.drawings.filter { !numbers.contains($0.number) }
        var taken = others.map { PilotLayout.hitRect(for: $0.shape, label: $0.label) }
        if let capsule = capsuleWindow, capsule.isVisible { taken.append(PilotGeometry.globalRect(fromAppKit: capsule.frame).insetBy(dx: -6, dy: -6)) }
        var leaders = others.compactMap(\.leader)
        let windows = PilotWindows.list().filter { !$0.putAside }.map(\.bounds)
        var groups: [(window: CGRect, items: [(member: PilotCalloutBatch.Member, thing: CGRect)])] = []
        for entry in ready {
            let window = windows.first { $0.contains(CGPoint(x: entry.thing.midX, y: entry.thing.midY)) } ?? entry.thing
            if let k = groups.firstIndex(where: { $0.window == window }) { groups[k].items.append(entry) } else { groups.append((window, [entry])) }
        }
        for group in groups {
            let elsewhere = others.compactMap(\.thing) + groups.filter { $0.window != group.window }.flatMap { $0.items.map(\.thing) }
            let surroundings = PilotCalloutLayout.Surroundings(window: group.window, room: room, taken: taken, leaders: leaders, things: elsewhere,
                                                               controls: seen.controls.filter { group.window.intersects($0) }, busy: seen.busy)
            let placed = PilotCalloutLayout.arrange(group.items.map { .init(text: $0.member.text, thing: $0.thing) }, in: surroundings)
            for (entry, spot) in zip(group.items, placed) {
                let member = entry.member
                var drawing = PilotOverlayModel.Drawing(shape: .card(spot.card), label: member.text, start: Date(), number: member.number, ink: member.mark.ink, about: member.about, kind: .callout)
                drawing.leader = spot.leader
                drawing.thing = entry.thing
                if let index = overlay.drawings.firstIndex(where: { $0.number == member.number }) { overlay.drawings[index] = drawing } else { overlay.drawings.append(drawing) }
                taken.append(spot.card.insetBy(dx: -6, dy: -6))
                leaders.append(spot.leader)
                recorder?.note("Drew #\(member.number) callout at \(PilotArranger.corners(pixels(of: entry.thing))) in \(Int(Date().timeIntervalSince(member.started) * 1000)) ms, its card \(spot.side == .inside ? "inside the window" : spot.side.rawValue)")
            }
        }
        if overlay.drawings.count > 30 { overlay.drawings.removeFirst(overlay.drawings.count - 30) }
        startDrawingHover()
    }

    /// Waits a set time on purpose, without ending the job: a time the user gave, or time to read. New words
    /// from the user end it when they change the job; a stop ends everything, as always.
    private func hold(_ seconds: Double, afterStill: Bool, command: PilotCommand) async -> PilotCommandResult {
        let began = Date()
        func result(_ ok: Bool, _ detail: String) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(began) * 1000)) }
        let before = phase
        phase = .waiting
        overlay.isThinking = false
        defer {
            waitLeft = nil
            if phase == .waiting { phase = before == .waiting ? .acting : before }
        }
        // An animation, an intro or a page still coming: the time starts once it has finished.
        var settled = 0.0
        if afterStill {
            waitLeft = Int(seconds.rounded(.up))
            settled = Double(await capture.waitUntilSettled(quiet: .milliseconds(700), timeout: .seconds(30)).milliseconds) / 1000
        }
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if Task.isCancelled { return result(false, "interrupted") }
            if mustRethink { return result(false, "Stopped waiting after \(Int(Date().timeIntervalSince(began))) s: the user said something.") }
            waitLeft = max(0, Int(until.timeIntervalSinceNow.rounded(.up)))
            try? await Task.sleep(for: .milliseconds(200))
        }
        recorder?.note("Waited \(String(format: "%g", seconds)) s" + (afterStill ? String(format: " after %.1f s for the screen to come to rest", settled) : ""))
        return result(true, "Waited \(String(format: "%g", seconds)) s" + (afterStill ? ", once the screen had come to rest." : "."))
    }

    /// Lets the user watch and read: while something plays or loads (watched by Jev, since a slow film
    /// looks still to the pixels), then for as long as reading what's new takes, from the words on it.
    /// The reading time runs on while the model thinks: it's the next click or key that waits for it.
    private func letThemRead(command: PilotCommand) async -> PilotCommandResult {
        let began = Date()
        func result(_ ok: Bool, _ detail: String) -> PilotCommandResult { .init(command: command, succeeded: ok, detail: detail, milliseconds: Int(Date().timeIntervalSince(began) * 1000)) }
        let before = phase
        phase = .waiting
        overlay.isThinking = false
        waitLeft = nil
        defer {
            waitLeft = nil
            if phase == .waiting { phase = before == .waiting ? .acting : before }
        }
        if capture.isRunning {
            await capture.waitUntilSettled(quiet: .milliseconds(400), timeout: .seconds(3))
        }
        if Task.isCancelled { return result(false, "interrupted") }
        if mustRethink { return result(false, "Stopped: the user said something.") }
        var playedFor = 0.0
        if let sorter {
            let watching = Date()
            while Date().timeIntervalSince(watching) < PilotPace.longestPlaying {
                guard let playing = try? await sorter.stillPlaying(), playing >= PilotJev.yes else { break }
                if Task.isCancelled { return result(false, "interrupted") }
                if mustRethink { return result(false, "Stopped watching after \(Int(Date().timeIntervalSince(began))) s: the user said something.") }
                try? await Task.sleep(for: .seconds(1))
            }
            playedFor = Date().timeIntervalSince(watching)
            if playedFor >= 1.5 { recorder?.note(String(format: "Watched it play for %.0f s", playedFor)) }
        }
        let read = await readScreen(since: linesRead)
        linesRead = read.lines
        // What came up after the last click has been on screen a while already.
        let sinceInput = lastInputAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let shownFor = min(sinceInput, max(capture.isRunning ? capture.secondsSinceBigChange : 0, sinceInput - PilotPace.transition))
        let reading = PilotPace.readingTime(words: read.words), left = max(0, reading - shownFor)
        readingUntil = Date().addingTimeInterval(left)
        let detail = String(format: "They get %.0f s to read it (%d new words)", reading, read.words)
            + (playedFor >= 1.5 ? String(format: ", after it played for %.0f s", playedFor) : "")
            + ". Your next click or key waits for that, so go on as soon as you know what's next."
        recorder?.note(detail)
        return result(true, detail)
    }

    /// Before a click or key: the rest of the time the user was given to read.
    private func finishReading() async {
        guard let until = readingUntil else { return }
        readingUntil = nil
        guard until.timeIntervalSinceNow > 0.1 else { return }
        let before = phase
        phase = .waiting
        overlay.isThinking = false
        defer {
            waitLeft = nil
            if phase == .waiting { phase = before == .waiting ? .acting : before }
        }
        let began = Date()
        while Date() < until {
            if Task.isCancelled || mustRethink { return }
            waitLeft = max(0, Int(until.timeIntervalSinceNow.rounded(.up)))
            try? await Task.sleep(for: .milliseconds(150))
        }
        recorder?.note(String(format: "Gave them %.1f s more to read before going on", Date().timeIntervalSince(began)))
    }

    /// The lines of text in the window in front, and how many words there are in those that weren't in `before`.
    private func readScreen(since before: Set<String>) async -> (lines: Set<String>, words: Int) {
        guard let window = try? await frontWindow() else { return ([], 0) }
        let lines = await PilotAccessibility.recognizeText(in: window, maxResults: 300).map { PilotPace.plain($0.label) }.filter { !$0.isEmpty }
        return (Set(lines), PilotPace.newWords(in: Set(lines).subtracting(before)))
    }

    /// Takes drawings away by number, or all of them.
    private func erase(_ numbers: [Int], command: PilotCommand) -> PilotCommandResult {
        // Ones still being aimed go too.
        for batch in calloutBatches { batch.drop(numbers) }
        for (id, pending) in pendingDrawings where numbers.isEmpty || numbers.contains(pending.number) {
            pending.task.cancel()
            pendingDrawings[id] = nil
        }
        let before = overlay.drawings.count
        if numbers.isEmpty { overlay.drawings.removeAll() } else { overlay.drawings.removeAll { numbers.contains($0.number) } }
        if overlay.drawings.isEmpty { stopDrawingHover() } else { hideClearButton() }
        let gone = before - overlay.drawings.count
        return PilotCommandResult(command: command, succeeded: true, detail: gone == 0 ? "There was nothing of that to take away." : "Taken away: \(gone).", milliseconds: 0)
    }

    /// Drawings in the order they were made, for the test.
    var drawingsForTrial: [PilotOverlayModel.Drawing] { overlay.drawings }

    func applyStyle(_ style: PilotBubbleStyle) {
        if let background = style.background { overlay.bubbleStyle.background = background }
        if let foreground = style.foreground { overlay.bubbleStyle.foreground = foreground }
        if let size = style.fontSize { overlay.bubbleStyle.fontSize = max(11, min(size, 34)) }
    }

    func confirm(_ message: String, seconds: Double) async -> Bool {
        resolveCountdown(false)
        let previous = phase
        phase = .confirming
        overlay.countdown = .init(message: message, total: seconds, start: Date())
        countdownNumber += 1
        let number = countdownNumber
        let allowed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            countdownContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                // Hear the user out first: it may be "don't send that yet".
                let deadline = Date().addingTimeInterval(PilotSteering.patience)
                while let self, self.countdownNumber == number, self.steering.undecided, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
                // A countdown that was called off mustn't end the next one early.
                if let self, self.countdownNumber == number { self.resolveCountdown(true) }
            }
        }
        if phase == .confirming { phase = allowed || steering.hasWords ? previous : .paused }
        recorder?.note("Safety pause “\(message)”: \(allowed ? "went ahead" : "stopped by the user")")
        return allowed
    }
}

// MARK: - Secrets

enum PilotSecrets {
    static let typeSafeAccount = "pilot.typesafe"

    static var typeSafeKey: String { KeychainStore().read(account: typeSafeAccount) ?? "" }

    @discardableResult
    static func saveTypeSafeKey(_ key: String) -> Bool { save(key, account: typeSafeAccount) }

    private static func save(_ key: String, account: String) -> Bool {
        // The keychain store removes the item when the value is empty.
        KeychainStore().save(key.trimmingCharacters(in: .whitespacesAndNewlines), account: account)
    }
}

// MARK: - Reply card and drawing hover

extension PilotController {
    /// A reply card sized for its text and put where it covers the least: near the capsule or
    /// the point it's about, away from Pilot's cursor, your pointer, drawings and recent clicks.
    func placedBubble(_ text: String, near anchor: CGPoint?) -> PilotOverlayModel.Bubble {
        let fontSize = CGFloat(overlay.bubbleStyle.fontSize ?? Double(PilotLayout.bubbleFontSize))
        let size = PilotLayout.bubbleSize(for: text, fontSize: fontSize)
        var avoid: [CGRect] = overlay.drawings.map { PilotLayout.hitRect(for: $0.shape, label: $0.label) }
        if let cursor = overlay.cursor { avoid.append(CGRect(x: cursor.x - 110, y: cursor.y - 110, width: 220, height: 220)) }
        let mouse = PilotGeometry.globalPoint(fromAppKit: NSEvent.mouseLocation)
        avoid.append(CGRect(x: mouse.x - 90, y: mouse.y - 90, width: 180, height: 180))
        avoid += overlay.ripples.map { CGRect(x: $0.point.x - 100, y: $0.point.y - 100, width: 200, height: 200) }
        let display = overlay.displayBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : overlay.displayBounds
        let origin = PilotLayout.bubbleOrigin(size: size, display: display, capsule: capsuleGlobalRect, near: anchor, avoid: avoid)
        return PilotOverlayModel.Bubble(text: text, anchor: anchor, start: Date(), origin: origin, size: size)
    }

    /// Watches the real pointer while drawings are up, to offer a clear button over them.
    func startDrawingHover() {
        guard hoverMonitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.drawingHoverChanged() }
        }) {
            hoverMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.drawingHoverChanged() }
            return event
        }) {
            hoverMonitors.append(local)
        }
    }

    func stopDrawingHover() {
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors.removeAll()
        hideClearButton()
    }

    private func drawingHoverChanged() {
        // Pilot moving the pointer itself isn't the user hovering.
        guard !isRunning || phase == .awaitingReply else { hideClearButton(); return }
        let mouse = NSEvent.mouseLocation
        if let button = clearButtonWindow, button.isVisible, button.frame.insetBy(dx: -6, dy: -6).contains(mouse) { return }
        let point = PilotGeometry.globalPoint(fromAppKit: mouse)
        if let drawing = overlay.drawings.last(where: { PilotLayout.hitRect(for: $0.shape, label: $0.label).contains(point) }) {
            showClearButton(for: drawing)
        } else {
            hideClearButton()
        }
    }

    private func showClearButton(for drawing: PilotOverlayModel.Drawing) {
        overlay.hoveredDrawing = drawing.id
        clearTarget = drawing.id
        let hit = PilotLayout.hitRect(for: drawing.shape, label: drawing.label)
        let centre = PilotLayout.clearButtonCentre(for: hit, display: overlay.displayBounds)
        let size = PilotClearButtonWindow.size
        let frame = PilotGeometry.appKitRect(fromGlobal: CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height))
        // One button, made once and moved: a new one on every movement of the mouse was thrown away while in use.
        let window: PilotClearButtonWindow
        if let made = clearButtonWindow {
            window = made
        } else {
            window = PilotClearButtonWindow()
            window.contentView = NSHostingView(rootView: PilotClearButton { [weak self] in self?.clearHoveredDrawing() })
            clearButtonWindow = window
        }
        if window.frame != frame { window.setFrame(frame, display: true) }
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// The button's click is handled first; the drawing and the button go after it.
    private func clearHoveredDrawing() {
        guard let id = clearTarget else { return }
        DispatchQueue.main.async { [weak self] in self?.removeDrawing(id) }
    }

    private func hideClearButton() {
        overlay.hoveredDrawing = nil
        clearTarget = nil
        clearButtonWindow?.orderOut(nil)
    }

    func removeDrawing(_ id: UUID) {
        overlay.drawings.removeAll { $0.id == id }
        recorder?.note("Cleared a drawing (clear button)")
        if overlay.drawings.isEmpty { stopDrawingHover() } else { hideClearButton() }
    }
}
