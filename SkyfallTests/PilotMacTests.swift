import XCTest
@testable import Skyfall

/// What macOS tells Pilot about menus, windows and the Mac itself.
final class PilotMacTests: XCTestCase {
    private let menus = [
        PilotMenuItem("Paper", [PilotMenuItem("Settings…", shortcut: "cmd+,")]),
        PilotMenuItem("Edit", [
            PilotMenuItem("Copy", shortcut: "cmd+c", enabled: false), PilotMenuItem("Delete"),
            PilotMenuItem("Find", [PilotMenuItem("Find…", shortcut: "cmd+f"), PilotMenuItem("Find Next", shortcut: "cmd+g")])
        ]),
        PilotMenuItem("Format", [PilotMenuItem("Bold", shortcut: "cmd+b", ticked: true), PilotMenuItem("Dashed List", shortcut: "cmd+shift+7"), PilotMenuItem("Align Left"), PilotMenuItem("Align Right")])
    ]

    func testShortcutsAreWrittenTheWayTheKeyToolTakesThem() {
        XCTAssertEqual(PilotMenus.shortcut("C", modifiers: 0, key: nil), "cmd+c")
        XCTAssertEqual(PilotMenus.shortcut("7", modifiers: 1, key: nil), "cmd+shift+7")
        XCTAssertEqual(PilotMenus.shortcut("F", modifiers: 4 | 8, key: nil), "ctrl+f")
        XCTAssertEqual(PilotMenus.shortcut(nil, modifiers: 2, key: 0x7B), "cmd+alt+left")
        XCTAssertNil(PilotMenus.shortcut(nil, modifiers: 0, key: nil))
        XCTAssertNil(PilotMenus.shortcut("", modifiers: 8, key: 0))
        for name in PilotSystemKeys.names.values { XCTAssertNotNil(PilotKeyCombo.parse("cmd+" + name), name) }
        // Every one of them has to press the key it was read from.
        for (code, name) in PilotSystemKeys.names where name != "enter" { XCTAssertEqual(PilotKeyCombo.parse(name).map { Int($0.keyCode) }, code, name) }
        for shortcut in PilotSystemKeys.standard { XCTAssertNotNil(PilotKeyCombo.parse(shortcut.keys), shortcut.keys) }
    }

    func testMenusAreToldInFewWords() {
        XCTAssertEqual(PilotMenus.listing(menus), """
        Paper: Settings… cmd+,
        Edit: Copy cmd+c, Delete, Find > (Find… cmd+f, Find Next cmd+g)
        Format: ✓Bold cmd+b, Dashed List cmd+shift+7, Align Left, Align Right
        """)
        let long = [PilotMenuItem("History", (1...200).map { PilotMenuItem("Page \($0)") })]
        XCTAssertTrue(PilotMenus.listing(long).hasSuffix("Page \(PilotMenus.longestMenu), and more"))
    }

    func testAMenuItemIsFoundByItsName() {
        func find(_ path: String...) -> String? { PilotMenus.find(path, in: menus)?.title }
        XCTAssertEqual(find("Format", "Bold"), "Bold")
        XCTAssertEqual(find("format", "dashed list"), "Dashed List")
        XCTAssertEqual(find("Edit", "Find", "Find"), "Find…")
        XCTAssertEqual(find("Edit", "Find Next"), "Find Next", "a level left out")
        XCTAssertEqual(find("Settings..."), "Settings…")
        XCTAssertEqual(find("Format", "Dashed"), "Dashed List")
        XCTAssertNil(find("Format", "Align"), "two could be meant")
        XCTAssertNil(find("Format", "Italic"))
        XCTAssertNil(find())
    }

    func testWhatCantBeChosenIsExplained() {
        func why(_ path: String...) -> String {
            if case .failure(let error) = PilotMenus.locate(path, in: menus) { return error.reason }
            return ""
        }
        XCTAssertTrue(why("Edit", "Copy").hasPrefix("“Copy” is greyed out right now."))
        XCTAssertTrue(why("Edit", "Copy").contains("click inside the part it's for"), "and what usually helps")
        XCTAssertEqual(why("Format", "Italic"), "There's no “Format > Italic”. “Format” has: Bold, Dashed List, Align Left, Align Right.")
        XCTAssertEqual(why("View", "Zoom"), "There's no “View > Zoom”. The menus are: Paper, Edit, Format.")
    }

    @MainActor
    func testOnlyRiskyMenuItemsPause() {
        func reason(_ path: String...) -> String? { PilotSafety.reason(for: .menu(path), targetLabel: nil, appName: "Paper", bundleID: "x.paper") }
        XCTAssertNotNil(reason("Edit", "Delete"))
        XCTAssertNotNil(reason("File", "Move to Trash"))
        for path in [["Format", "Bold"], ["Edit", "Delete…"], ["Edit", "Find and Replace"], ["Format", "Copy Format"]] {
            XCTAssertNil(PilotSafety.reason(for: .menu(path), targetLabel: nil, appName: "Paper", bundleID: "x.paper"), path.joined(separator: " > "))
        }
    }

    func testOnlyNewsIsTold() {
        var situation = PilotSituation()
        let first = situation.news(windows: "Windows: A.", app: "Paper", menus: "Edit: Copy")
        XCTAssertTrue(first?.contains("Windows: A.") == true && first?.contains("Edit: Copy") == true)
        XCTAssertNil(situation.news(windows: "Windows: A.", app: "Paper", menus: "Edit: Copy"))
        XCTAssertEqual(situation.news(windows: "Windows: B.", app: "Paper", menus: ""), "Windows: B.")
        XCTAssertTrue(situation.news(windows: "Windows: B.", app: "Ledger", menus: "File: Open")?.contains("menus of Ledger") == true)
    }

    func testWindowsAreListedFrontFirstInThePicturesPixels() {
        let windows = [PilotWindowInfo(app: "Paper", pid: 1, title: "Letter", bounds: CGRect(x: 100, y: 50, width: 800, height: 600)),
                       PilotWindowInfo(app: "Ledger", pid: 2, title: "", bounds: CGRect(x: 0, y: 400, width: 90, height: 90), putAside: true)]
        XCTAssertEqual(PilotArranger.listing(windows) { CGRect(x: $0.minX / 2, y: $0.minY / 2, width: $0.width / 2, height: $0.height / 2) },
                       "Windows, front first: Paper “Letter” [50, 25, 450, 325]. Put aside by Stage Manager, as thumbnails: Ledger [0, 200, 45, 245].")
    }

    func testOnlyChangedSystemShortcutsAreTold() {
        func entry(_ on: Bool, _ keys: [Int]) -> [String: Any] { ["enabled": NSNumber(value: on), "value": ["parameters": keys.map(NSNumber.init), "type": "standard"]] }
        XCTAssertEqual(PilotSystemKeys.changes([:]), [])
        XCTAssertEqual(PilotSystemKeys.changes(["64": entry(true, [32, 49, 0x100000])]), [], "the way it comes")
        XCTAssertEqual(PilotSystemKeys.changes(["64": entry(true, [32, 49, 0x100000 | 0x80000])]), ["system search is cmd+alt+space"])
        XCTAssertEqual(PilotSystemKeys.changes(["32": entry(false, [])]), ["Mission Control is off (normally ctrl+up)"])
    }

    func testTheWayToAMenuItem() {
        let next = menus[1].children[2].children[1]
        XCTAssertEqual(PilotMenus.trail(to: next, in: menus).map(\.title), ["Edit", "Find", "Find Next"])
        XCTAssertEqual(PilotMenus.trail(to: PilotMenuItem("Other"), in: menus).map(\.title), [])
    }

    // MARK: Windows by hand

    func testAWindowIsMovedAndSizedLikeAHandDoesIt() {
        let big = CGRect(x: 100, y: 50, width: 1200, height: 800), small = CGRect(x: 20, y: 30, width: 600, height: 500)
        XCTAssertEqual(PilotArranger.legs(from: big, to: small).map(\.grip), [.title], "moving and sizing in one go")
        XCTAssertEqual(PilotArranger.legs(from: small, to: big).map(\.grip), [.title])
        XCTAssertEqual(PilotArranger.legs(from: big, to: big.offsetBy(dx: 40, dy: 0)).map(\.grip), [.title])
        XCTAssertEqual(PilotArranger.legs(from: big, to: big.offsetBy(dx: 1, dy: 1)), [], "it's there already")
        for (from, to) in [(big, small), (small, big)] {
            let legs = PilotArranger.legs(from: from, to: to)
            XCTAssertEqual(legs.first?.from, from)
            XCTAssertEqual(legs.last?.to, to)
            for leg in legs {
                XCTAssertEqual(leg.frame(at: 0), leg.from)
                XCTAssertEqual(leg.frame(at: 1), leg.to)
                XCTAssertTrue(leg.frame(at: 0.5).insetBy(dx: -1, dy: -1).contains(leg.hand(on: leg.frame(at: 0.5))), "the cursor stays on it")
                XCTAssertLessThanOrEqual(leg.seconds, 0.6)
            }
        }
    }

    /// The test app's own window, so nothing of the user's is touched.
    @MainActor
    func testARealWindowGoesThere() throws {
        guard PilotInput.isTrusted(), let screen = NSScreen.main?.visibleFrame else { throw XCTSkip("needs Accessibility") }
        let window = NSWindow(contentRect: CGRect(x: screen.minX + 200, y: screen.minY + 200, width: 500, height: 400), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Gliding test"
        window.orderFrontRegardless()
        defer { window.close() }
        let target = PilotGeometry.globalRect(fromAppKit: CGRect(x: screen.minX + 60, y: screen.minY + 120, width: 700, height: 460))
        // On the main thread: an app may only ask itself there.
        let held = try PilotArranger.hold(getpid(), window: "Gliding test").get()
        XCTAssertEqual(held.frame.width, 500)
        for leg in PilotArranger.legs(from: held.frame, to: target) { PilotArranger.carry(held, by: leg, to: leg.frame(at: 0.5)) }
        XCTAssertEqual(window.frame.width, 600, accuracy: 1, "halfway")
        XCTAssertEqual(PilotArranger.settle(held, in: target), target)
    }

    /// How smooth it is with a window of another app: `TEST_RUNNER_PILOT_WINDOW=<pid>,<file to write to>`.
    @MainActor
    func testHowFastAWindowFollows() async throws {
        guard let asked = ProcessInfo.processInfo.environment["PILOT_WINDOW"]?.split(separator: ","), asked.count == 2, let pid = pid_t(asked[0]) else { throw XCTSkip("only on request") }
        let lines = try await Task.detached {
            let held = try PilotArranger.hold(pid, window: nil).get()
            let target = CGRect(x: held.frame.minX + 250, y: held.frame.minY + 60, width: held.frame.width + 200, height: held.frame.height + 100)
            var lines: [String] = []
            for leg in PilotArranger.legs(from: held.frame, to: target) {
                var times: [Double] = []
                for step in 1...60 {
                    let began = Date()
                    PilotArranger.carry(held, by: leg, to: leg.frame(at: Double(step) / 60))
                    times.append(Date().timeIntervalSince(began) * 1000)
                    usleep(8000)
                }
                times.sort()
                lines.append(String(format: "\(leg.grip): median %.1f ms, slowest %.1f ms a step", times[30], times[59]))
            }
            return lines + ["ended \(String(describing: PilotArranger.settle(held, in: target))), wanted \(target)"]
        }.value
        try lines.joined(separator: "\n").write(toFile: String(asked[1]), atomically: true, encoding: .utf8)
    }

    /// Stage Manager piles thumbnails over each other: a click has to land on the one meant.
    func testAThumbnailIsClickedWhereOthersDontCoverIt() {
        let front = PilotWindowInfo(app: "Phi", pid: 1, title: "Videos", bounds: CGRect(x: 10, y: 100, width: 150, height: 100), putAside: true)
        let behind = PilotWindowInfo(app: "Phi", pid: 1, title: "2048", bounds: CGRect(x: 20, y: 90, width: 150, height: 100), putAside: true)
        let spot = PilotController.uncovered(behind, under: [front, behind])
        XCTAssertTrue(behind.bounds.contains(spot))
        XCTAssertFalse(front.bounds.contains(spot))
        XCTAssertEqual(PilotController.uncovered(front, under: [front, behind]), CGPoint(x: 85, y: 150))
    }

    @MainActor
    func testThisMacIsDescribed() {
        var setup = PilotThisMac.setup()
        XCTAssertFalse(setup.model.isEmpty)
        XCTAssertFalse(setup.model.contains("\0"))
        XCTAssertGreaterThan(setup.screens, 0)
        setup.stageManager = false
        XCTAssertFalse(PilotThisMac.describe(setup, usable: .zero).contains("Stage Manager"))
        setup.stageManager = true
        XCTAssertTrue(PilotThisMac.describe(setup, usable: CGRect(x: 0, y: 20, width: 1280, height: 680)).contains("[0, 20, 1280, 700]"))
    }

    /// The menus of every app that's open, read only. Nothing is opened or chosen, and only sizes and
    /// times are written down: `TEST_RUNNER_PILOT_MENUS=<file to write to>`.
    @MainActor
    func testReadingRealMenus() async throws {
        guard let path = ProcessInfo.processInfo.environment["PILOT_MENUS"] else { throw XCTSkip("only on request") }
        var lines = ["trusted: \(PilotInput.isTrusted())", PilotThisMac.describe(PilotThisMac.setup(), usable: .zero), "windows: \(PilotWindows.list().count)"]
        func count(_ items: [PilotMenuItem]) -> Int { items.reduce(0) { $0 + 1 + count($1.children) } }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != getpid() {
            let pid = app.processIdentifier
            for limit in [0.4, 3] {
                let began = Date()
                let menus = await Task.detached { PilotMenus.read(pid, within: limit) }.value
                lines.append("\(app.localizedName ?? "?"), up to \(limit) s: \(count(menus)) items, \(PilotMenus.listing(menus).count) characters, \(Int(Date().timeIntervalSince(began) * 1000)) ms")
            }
        }
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}
