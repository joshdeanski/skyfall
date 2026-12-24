import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import Skyfall

// MARK: - Command language

final class PilotCommandParserTests: XCTestCase {

    func testBatchEndingAndInputFlags() {
        XCTAssertTrue(PilotCommand.look.endsBatch)
        XCTAssertTrue(PilotCommand.done(nil).endsBatch)
        XCTAssertTrue(PilotCommand.ask("?").endsBatch)
        XCTAssertFalse(PilotCommand.key("cmd+t").endsBatch)
        XCTAssertTrue(PilotCommand.key("cmd+t").isInput)
        XCTAssertFalse(PilotCommand.say("hi").isInput)
    }

}

// MARK: - Geometry, keys, safety, fast path

final class PilotSupportTests: XCTestCase {
    func testImageToScreenMappingOnOffsetDisplay() {
        let bounds = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let size = PilotGeometry.scaledSize(for: bounds.size, maxDimension: 1280)
        XCTAssertEqual(size, CGSize(width: 1280, height: 800))
        let screen = PilotGeometry.screenPoint(fromImagePoint: CGPoint(x: 640, y: 400), imageSize: size, displayBounds: bounds)
        XCTAssertEqual(screen.x, -720, accuracy: 0.01)
        XCTAssertEqual(screen.y, 450, accuracy: 0.01)
        let back = PilotGeometry.imagePoint(fromScreenPoint: screen, imageSize: size, displayBounds: bounds)
        XCTAssertEqual(back.x, 640, accuracy: 0.01)
        XCTAssertEqual(back.y, 400, accuracy: 0.01)
        // Out-of-range model coordinates are clamped to the display.
        let clamped = PilotGeometry.screenPoint(fromImagePoint: CGPoint(x: 5000, y: -20), imageSize: size, displayBounds: bounds)
        XCTAssertLessThan(clamped.x, bounds.maxX)
        XCTAssertEqual(clamped.y, 0, accuracy: 0.01)
        XCTAssertEqual(PilotGeometry.scaledSize(for: CGSize(width: 800, height: 600), maxDimension: 1280), CGSize(width: 800, height: 600))
    }

    func testSettleIgnoresCaretsClockAndSlivers() {
        XCTAssertFalse(PilotScreenCapture.isMeaningfulChange(CGRect(x: 900, y: 4, width: 120, height: 20)), "menu bar clock")
        XCTAssertFalse(PilotScreenCapture.isMeaningfulChange(CGRect(x: 300, y: 300, width: 2, height: 18)), "text caret")
        XCTAssertFalse(PilotScreenCapture.isMeaningfulChange(CGRect(x: 300, y: 300, width: 20, height: 20)), "tiny spinner")
        XCTAssertTrue(PilotScreenCapture.isMeaningfulChange(CGRect(x: 100, y: 200, width: 400, height: 300)), "a window redrawing")
    }

    @MainActor
    func testComboKeysComeUpTogether() {
        let keys = PilotInput.modifierKeys(for: [.maskControl, .maskShift, .maskCommand])
        XCTAssertEqual(PilotInput.goingDown(keys).map(\.held.rawValue), [CGEventFlags.maskControl.rawValue, CGEventFlags([.maskControl, .maskShift]).rawValue, CGEventFlags([.maskControl, .maskShift, .maskCommand]).rawValue])
        let up = PilotInput.comingUp(keys)
        XCTAssertEqual(up.map(\.code), keys.map(\.0).reversed(), "every key is let go")
        XCTAssertTrue(up.allSatisfy { $0.held.isEmpty }, "no modifier is ever the last one left, which looks like a tap on it")
    }

    /// Home and End in a real Mac text view, as they are and the way Pilot presses them.
    @MainActor
    func testHomeAndEndStayOnTheLineInText() throws {
        func press(_ combo: String, fixed: Bool) throws -> NSRange {
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            view.string = "Title\nfirst item\nsecond item"
            view.setSelectedRange(NSRange(location: 12, length: 0))
            // Never shown: a text view only takes keys when it's in a window.
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.makeFirstResponder(view)
            var keys = try XCTUnwrap(PilotKeyCombo.parse(combo, layout: [:]))
            if fixed { keys = keys.inMacText(focusIsText: true) }
            let characters = [kVK_Home: NSHomeFunctionKey, kVK_End: NSEndFunctionKey, kVK_LeftArrow: NSLeftArrowFunctionKey, kVK_RightArrow: NSRightArrowFunctionKey, kVK_UpArrow: NSUpArrowFunctionKey, kVK_DownArrow: NSDownArrowFunctionKey]
            let character = String(UnicodeScalar(UInt16(try XCTUnwrap(characters[Int(keys.keyCode)])))!)
            var held: NSEvent.ModifierFlags = [.function, .numericPad]
            if keys.flags.contains(.maskCommand) { held.insert(.command) }
            if keys.flags.contains(.maskShift) { held.insert(.shift) }
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                              characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keys.keyCode)))
            return view.selectedRange()
        }
        XCTAssertEqual(try press("shift+Home", fixed: false), NSRange(location: 0, length: 12), "a Mac selects everything above, title and all")
        XCTAssertEqual(try press("End", fixed: false), NSRange(location: 12, length: 0), "and End leaves the caret where it was")

        XCTAssertEqual(try press("shift+Home", fixed: true), NSRange(location: 6, length: 6))
        XCTAssertEqual(try press("shift+End", fixed: true), NSRange(location: 12, length: 4))
        XCTAssertEqual(try press("Home", fixed: true), NSRange(location: 6, length: 0))
        XCTAssertEqual(try press("End", fixed: true), NSRange(location: 16, length: 0))
        XCTAssertEqual(try press("cmd+End", fixed: true), NSRange(location: 28, length: 0))
        XCTAssertEqual(try press("cmd+shift+Home", fixed: true), NSRange(location: 0, length: 12))
    }

    func testHomeAndEndOutsideTextAreLeftAlone() throws {
        for combo in ["Home", "End", "cmd+End", "cmd+shift+Home", "cmd+Left", "a"] {
            let keys = try XCTUnwrap(PilotKeyCombo.parse(combo, layout: ["a": 0]))
            XCTAssertEqual(keys.inMacText(focusIsText: false), keys, "\(combo): ⌘← would leave a web page")
        }
        let selecting = try XCTUnwrap(PilotKeyCombo.parse("shift+Home", layout: [:]))
        XCTAssertEqual(PilotKeyCombo.parse("cmd+Home", layout: [:])!.inMacText(focusIsText: nil), PilotKeyCombo.parse("cmd+Up", layout: [:]), "the start of the text, where it isn't known what has the keyboard")
        XCTAssertEqual(PilotKeyCombo.parse("End", layout: [:])!.inMacText(focusIsText: nil), PilotKeyCombo.parse("End", layout: [:]), "⌘→ could leave a web page")
        XCTAssertEqual(selecting.inMacText(focusIsText: false), PilotKeyCombo.parse("cmd+shift+Left", layout: [:]), "selecting means text, even in an app that doesn't tell")
    }

    func testKeyCombos() {
        let ansi = PilotKeyCombo.ansiCharacters
        XCTAssertEqual(PilotKeyCombo.parse("cmd+t", layout: ansi), PilotKeyCombo(keyCode: CGKeyCode(kVK_ANSI_T), flags: .maskCommand))
        XCTAssertEqual(PilotKeyCombo.parse("Command-Shift-T", layout: ansi), PilotKeyCombo(keyCode: CGKeyCode(kVK_ANSI_T), flags: [.maskCommand, .maskShift]))
        XCTAssertEqual(PilotKeyCombo.parse("ctrl+left", layout: ansi), PilotKeyCombo(keyCode: CGKeyCode(kVK_LeftArrow), flags: .maskControl))
        XCTAssertEqual(PilotKeyCombo.parse("return", layout: ansi), PilotKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: []))
        XCTAssertEqual(PilotKeyCombo.parse("⌘⇧N", layout: ansi)?.flags.contains(.maskCommand), true)
        XCTAssertEqual(PilotKeyCombo.parse("⌘⇧N", layout: ansi)?.flags.contains(.maskShift), true)
        XCTAssertEqual(PilotKeyCombo.parse("cmd+T", layout: ansi)?.flags.contains(.maskShift), true)
        XCTAssertEqual(PilotKeyCombo.parse("opt+cmd+esc", layout: ansi), PilotKeyCombo(keyCode: CGKeyCode(kVK_Escape), flags: [.maskAlternate, .maskCommand]))
        XCTAssertNil(PilotKeyCombo.parse("hyper+x", layout: ansi))
        XCTAssertNil(PilotKeyCombo.parse("cmd", layout: ansi))
        XCTAssertNotNil(PilotKeyCombo.parse("cmd+z"), "should resolve with the live keyboard layout too")
    }

    func testSafetyPausesOnlyRiskyActions() {
        XCTAssertNotNil(PilotSafety.reason(for: .click(.element(1), button: .left, count: 1), targetLabel: "Send", appName: "Mail", bundleID: "com.apple.mail"))
        XCTAssertNotNil(PilotSafety.reason(for: .click(nil, button: .left, count: 1), targetLabel: "Place order", appName: "Safari", bundleID: "com.apple.Safari"))
        XCTAssertNotNil(PilotSafety.reason(for: .click(nil, button: .left, count: 1), targetLabel: "Delete Forever", appName: nil, bundleID: nil))
        XCTAssertNil(PilotSafety.reason(for: .click(nil, button: .left, count: 1), targetLabel: "Sender details", appName: nil, bundleID: nil), "whole words only")
        XCTAssertNil(PilotSafety.reason(for: .click(nil, button: .left, count: 1), targetLabel: "Compose", appName: "Mail", bundleID: "com.apple.mail"))
        XCTAssertNil(PilotSafety.reason(for: .click(nil, button: .right, count: 1), targetLabel: "Delete", appName: nil, bundleID: nil))
        XCTAssertNotNil(PilotSafety.reason(for: .key("return"), targetLabel: nil, appName: "Messages", bundleID: "com.apple.MobileSMS"))
        XCTAssertNil(PilotSafety.reason(for: .key("return"), targetLabel: nil, appName: "TextEdit", bundleID: "com.apple.TextEdit"))
        XCTAssertNotNil(PilotSafety.reason(for: .type("hey\n", into: nil), targetLabel: nil, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap"))
        XCTAssertNil(PilotSafety.reason(for: .type("hey", into: nil), targetLabel: nil, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap"))
        XCTAssertNotNil(PilotSafety.reason(for: .key("cmd+delete"), targetLabel: nil, appName: "Finder", bundleID: "com.apple.finder"))
        XCTAssertNil(PilotSafety.reason(for: .scroll(.down, amount: 3, at: nil), targetLabel: nil, appName: nil, bundleID: nil))
    }

    func testAppLookup() {
        XCTAssertNotNil(PilotApps.applicationURL(named: "TextEdit"))
        XCTAssertNotNil(PilotApps.applicationURL(named: "finder"))
        XCTAssertNotNil(PilotApps.applicationURL(named: "settings"))
        XCTAssertNil(PilotApps.applicationURL(named: "NotARealAppNameXYZ"))
    }

    func testScenePromptLinesUseImageCoordinates() {
        let frame = PilotEncodedFrame(jpeg: Data([1]), pixelSize: CGSize(width: 1280, height: 800), displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900), capturedAt: Date(), sequence: 1)
        let scene = PilotScene(appName: "Safari", elements: [
            PilotElement(id: 1, role: "AXButton", label: "Back \"arrow\"", frame: CGRect(x: 0, y: 0, width: 90, height: 90), source: .accessibility),
            PilotElement(id: 2, role: "AXTextField", label: "Search", frame: CGRect(x: 720, y: 450, width: 0, height: 0), source: .accessibility, isEnabled: false)
        ])
        let lines = scene.promptLines(frame: frame)
        XCTAssertEqual(lines, "@1 button \"Back 'arrow'\" (40,40)\n@2 field \"Search\" (640,400) disabled")
    }

    func testDedupeKeepsInteractiveElementsAndTheirLabels() {
        let text = PilotElement(id: 0, role: "AXStaticText", label: "Send", frame: CGRect(x: 10, y: 10, width: 40, height: 20), source: .accessibility)
        let button = PilotElement(id: 0, role: "AXButton", label: "", frame: CGRect(x: 9, y: 9, width: 42, height: 22), source: .accessibility)
        let other = PilotElement(id: 0, role: "AXButton", label: "Cancel", frame: CGRect(x: 100, y: 10, width: 40, height: 20), source: .accessibility)
        let result = PilotAccessibility.dedupe([text, button, other])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].role, "AXButton")
        XCTAssertEqual(result[0].label, "Send")
    }

    func testHexColours() {
        XCTAssertNotNil(Color(pilotHex: "#FF0000"))
        XCTAssertNotNil(Color(pilotHex: "f00"))
        XCTAssertNotNil(Color(pilotHex: "#11223344"))
        XCTAssertNotNil(Color(pilotHex: "red"))
        XCTAssertNil(Color(pilotHex: "#12"))
        XCTAssertNil(Color(pilotHex: "banana"))
    }

}

// MARK: - Executor and planner (with a fake mouse and keyboard)

@MainActor
private final class FakeInput: PilotInputDriving {
    var events: [String] = []
    var currentLocation: CGPoint = CGPoint(x: 5, y: 5)

    func move(to point: CGPoint, dragging button: CGMouseButton?) async throws {
        events.append("move \(Int(point.x)),\(Int(point.y))")
        currentLocation = point
    }

    func hover(at point: CGPoint) async throws {
        events.append("hover \(Int(point.x)),\(Int(point.y))")
        currentLocation = point
    }

    func click(at point: CGPoint, button: PilotMouseButton, count: Int) async throws {
        events.append("click \(Int(point.x)),\(Int(point.y)) \(button.rawValue) x\(count)")
        currentLocation = point
    }

    func drag(along points: [CGPoint]) async throws {
        events.append("drag " + points.map { "\(Int($0.x)),\(Int($0.y))" }.joined(separator: "->"))
    }

    func scroll(dx: Int, dy: Int, at point: CGPoint?) async throws {
        events.append("scroll \(dx),\(dy)")
    }

    func type(_ text: String) async throws {
        events.append("type \(text)")
    }

    func paste(_ text: String) async throws {
        events.append("paste \(text)")
    }

    func press(_ combo: String) async throws {
        events.append("key \(combo)")
    }

    func releaseAll() {
        events.append("release")
    }
}

@MainActor
private final class FakePresenter: PilotPresenting {
    var bubbles: [String] = []
    var notes: [String] = []
    var drawings: [PilotScreenShape] = []
    var confirmations: [String] = []
    var allowConfirmations = true
    var style = PilotBubbleStyle()

    func showBubble(_ text: String, near point: CGPoint?) { bubbles.append(text) }
    func showNote(_ text: String) { notes.append(text) }
    func draw(_ shape: PilotScreenShape, label: String?) { drawings.append(shape) }
    func clearDrawings() { drawings.removeAll() }
    func applyStyle(_ style: PilotBubbleStyle) { self.style = style }
    func confirm(_ message: String, seconds: Double) async -> Bool {
        confirmations.append(message)
        return allowConfirmations
    }
}

@MainActor
private final class FakeSystem: PilotSystemActions {
    var opened: [String] = []
    func openApplication(named name: String) async -> String? {
        opened.append(name)
        return name == "Nope" ? "No app named “Nope” is installed." : nil
    }
    func openURL(_ url: URL) -> Bool {
        opened.append(url.absoluteString)
        return true
    }
}

@MainActor
final class PilotExecutorTests: XCTestCase {
    private let frame = PilotEncodedFrame(jpeg: Data([1]), pixelSize: CGSize(width: 1280, height: 800), displayBounds: CGRect(x: 0, y: 0, width: 2560, height: 1600), capturedAt: Date(), sequence: 1)
    private let scene = PilotScene(appName: "Notes", elements: [
        PilotElement(id: 1, role: "AXButton", label: "New Note", frame: CGRect(x: 100, y: 100, width: 40, height: 20), source: .accessibility),
        PilotElement(id: 2, role: "AXButton", label: "Delete", frame: CGRect(x: 300, y: 100, width: 40, height: 20), source: .accessibility)
    ])

    func testMapsImageCoordinatesAndElementReferences() async {
        let input = FakeInput()
        let presenter = FakePresenter()
        let executor = PilotExecutor(input: input, presenter: presenter, system: FakeSystem())
        executor.safetyChecksEnabled = false
        executor.frame = frame
        executor.scene = scene

        var result = await executor.execute(.click(.point(CGPoint(x: 640, y: 400)), button: .left, count: 1))
        XCTAssertTrue(result.succeeded)
        result = await executor.execute(.click(.element(1), button: .left, count: 2))
        XCTAssertTrue(result.succeeded)
        result = await executor.execute(.type("hi", into: .element(1)))
        XCTAssertTrue(result.succeeded)
        result = await executor.execute(.scroll(.up, amount: 4, at: nil))
        XCTAssertTrue(result.succeeded)
        result = await executor.execute(.click(.element(99), button: .left, count: 1))
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.detail, "unknown element @99")

        XCTAssertEqual(input.events, [
            "click 1280,800 left x1",
            "click 120,110 left x2",
            "click 120,110 left x1",
            "type hi",
            "scroll 0,-4"
        ])
    }

    func testSafetyPauseCanStopAnAction() async {
        let input = FakeInput()
        let presenter = FakePresenter()
        let executor = PilotExecutor(input: input, presenter: presenter, system: FakeSystem())
        executor.frame = frame
        executor.scene = scene

        presenter.allowConfirmations = false
        let stopped = await executor.execute(.click(.element(2), button: .left, count: 1))
        XCTAssertFalse(stopped.succeeded)
        XCTAssertEqual(presenter.confirmations, ["Delete…"])
        XCTAssertTrue(input.events.isEmpty, "nothing was clicked")

        presenter.allowConfirmations = true
        let allowed = await executor.execute(.click(.element(2), button: .left, count: 1))
        XCTAssertTrue(allowed.succeeded)
        XCTAssertEqual(input.events, ["click 320,110 left x1"])

        // A plain click doesn't pause.
        _ = await executor.execute(.click(.element(1), button: .left, count: 1))
        XCTAssertEqual(presenter.confirmations.count, 2)
    }

    func testPresenterAndSystemCommands() async {
        let input = FakeInput()
        let presenter = FakePresenter()
        let system = FakeSystem()
        let executor = PilotExecutor(input: input, presenter: presenter, system: system)
        executor.frame = frame
        executor.scene = scene

        _ = await executor.execute(.say("Yes, I can hear you"))
        _ = await executor.execute(.note("Opening Notes"))
        _ = await executor.execute(.style(PilotBubbleStyle(background: nil, foreground: "red", fontSize: 48)))
        _ = await executor.execute(.draw(.highlight(element: 1), label: "Here"))
        _ = await executor.execute(.draw(.box(CGRect(x: 10, y: 10, width: 100, height: 50)), label: nil))
        let opened = await executor.execute(.open("Notes"))
        let missing = await executor.execute(.open("Nope"))
        _ = await executor.execute(.openURL("https://example.com"))

        XCTAssertEqual(presenter.bubbles, ["Yes, I can hear you"])
        XCTAssertEqual(presenter.notes, ["Opening Notes"])
        XCTAssertEqual(presenter.style.foreground, "red")
        XCTAssertEqual(presenter.drawings.count, 2)
        if case .box(let rect) = presenter.drawings[1] {
            XCTAssertEqual(rect, CGRect(x: 20, y: 20, width: 200, height: 100), "image pixels are doubled onto a 2x-wide display")
        } else {
            XCTFail("expected a box")
        }
        XCTAssertTrue(opened.succeeded)
        XCTAssertFalse(missing.succeeded)
        XCTAssertEqual(system.opened, ["Notes", "Nope", "https://example.com"])
    }
}

// MARK: - Planner brain against a scripted streaming model

private final class StubSSEProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [String] = []
    nonisolated(unsafe) static var requests: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            Self.requests.append(data)
        } else if let body = request.httpBody {
            Self.requests.append(body)
        }
        let reply = Self.replies.isEmpty ? "done" : Self.replies.removeFirst()
        var sse = ""
        // "TOOLS:" replies stream OpenAI-style tool calls: TOOLS:name|{json};name|{json}
        if reply.hasPrefix("TOOLS:") {
            let calls = reply.dropFirst(6).split(separator: ";").map { $0.split(separator: "|", maxSplits: 1).map(String.init) }
            for (index, call) in calls.enumerated() {
                let first: [String: Any] = ["choices": [["delta": ["tool_calls": [["index": index, "id": "call_\(index)", "function": ["name": call[0], "arguments": ""]]]]]]]
                let args = call.count > 1 ? call[1] : "{}"
                let second: [String: Any] = ["choices": [["delta": ["tool_calls": [["index": index, "function": ["arguments": args]]]]]]]
                for chunk in [first, second] {
                    sse += "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: chunk), as: UTF8.self) + "\n\n"
                }
            }
            sse += "data: [DONE]\n\n"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(sse.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        // Stream the reply a few characters at a time, like a real model.
        var index = reply.startIndex
        while index < reply.endIndex {
            let end = reply.index(index, offsetBy: 7, limitedBy: reply.endIndex) ?? reply.endIndex
            let piece = String(reply[index..<end])
            let json = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": piece]]]])
            sse += "data: " + String(decoding: json, as: UTF8.self) + "\n\n"
            index = end
        }
        sse += "data: [DONE]\n\n"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(sse.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private final class FakeContext: PilotRunContext {
    let executor: PilotExecutor
    let input = FakeInput()
    let presenter = FakePresenter()
    var observed = 0
    var timings: [PilotTurnTiming] = []
    var replies: [String] = []
    let frame = PilotEncodedFrame(jpeg: Data([0xFF, 0xD8, 0xFF]), pixelSize: CGSize(width: 1000, height: 600), displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 600), capturedAt: Date(), sequence: 1)
    let scene = PilotScene(appName: "TextEdit", elements: [
        PilotElement(id: 1, role: "AXTextArea", label: "Document", frame: CGRect(x: 100, y: 100, width: 800, height: 400), source: .accessibility)
    ])

    init() {
        executor = PilotExecutor(input: input, presenter: presenter, system: FakeSystem())
        executor.safetyChecksEnabled = false
    }

    /// Words that "arrive" while the first step is running, delivered before the second step.
    var speechDuringFirstStep: String?

    func observe(settle: Bool) async throws -> (PilotEncodedFrame, PilotScene) {
        observed += 1
        return (frame, scene)
    }

    func execute(_ command: PilotCommand, frame: PilotEncodedFrame, scene: PilotScene) async -> PilotCommandResult {
        executor.frame = frame
        executor.scene = scene
        return await executor.execute(command)
    }

    func status(_ text: String) {}
    func setThinking(_ thinking: Bool) {}
    func record(_ timing: PilotTurnTiming) { timings.append(timing) }
    func reply(_ text: String) { replies.append(text) }
    var pendingSteering: [String] = []
    var hasNewWords: Bool { !pendingSteering.isEmpty }
    var mustRethink: Bool { false }
    func clearToAct() async {}
    func wordsSorted() async {}
    func takeSteering() -> [String] {
        if observed == 1, let speech = speechDuringFirstStep, !input.events.isEmpty {
            pendingSteering.append(speech)
            speechDuringFirstStep = nil
        }
        defer { pendingSteering.removeAll() }
        return pendingSteering
    }
}

@MainActor
final class PilotPlannerBrainTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubSSEProtocol.replies = []
        StubSSEProtocol.requests = []
    }

}

// MARK: - Claude Code sign-in and session logs

final class PilotClaudeCodeAndLogTests: XCTestCase {

    func testSessionLogWritesOneFilePerSession() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try XCTUnwrap(PilotSessionLog(header: ["Brain: test"], in: folder))
        log.write("Request (typed): open Safari")
        log.detail("model› open \"Safari\"")
        log.close(reason: "test")
        let text = try String(contentsOf: log.url, encoding: .utf8)
        XCTAssertTrue(text.contains("Skyfall session"))
        XCTAssertTrue(text.contains("Brain: test"))
        XCTAssertTrue(text.contains("Request (typed): open Safari"))
        XCTAssertFalse(text.contains("model› open"), "only in the details")
        XCTAssertTrue(text.contains("Session ended (test)"))
        let details = try String(contentsOf: log.detailsFolder.appendingPathComponent("details.txt"), encoding: .utf8)
        XCTAssertTrue(details.contains("model› open \"Safari\""))
    }
}

// MARK: - Listening and busy screens

final class PilotListeningTests: XCTestCase {
    func testEchoFilterDropsWhatTheSpeakersJustSaid() {
        let video = PilotEchoFilter.words("hey everyone it's Zoe and today I teamed up with some friends to turn the lights out")
        XCTAssertTrue(PilotEchoFilter.isEcho("Hey everyone Zoe", recentSystemSpeech: video))
        XCTAssertTrue(PilotEchoFilter.isEcho("I teamed up with", recentSystemSpeech: video))
        XCTAssertFalse(PilotEchoFilter.isEcho("mute the video and turn captions off", recentSystemSpeech: video))
        XCTAssertFalse(PilotEchoFilter.isEcho("scroll down", recentSystemSpeech: []))
        XCTAssertFalse(PilotEchoFilter.isEcho("open Safari", recentSystemSpeech: video))
    }

    func testClassifiesStopsFillersAndInstructions() {
        XCTAssertEqual(PilotUtterance.classify("Stop"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("wait, go back to the start"), .stop(rest: "go back to the start"))
        XCTAssertEqual(PilotUtterance.classify("hold on"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("Yeah"), .filler)
        XCTAssertEqual(PilotUtterance.classify("Now"), .filler)
        XCTAssertEqual(PilotUtterance.classify("um so"), .filler)
        XCTAssertEqual(PilotUtterance.classify("Turn the captions off"), .instruction("Turn the captions off"))
        XCTAssertEqual(PilotUtterance.classify("Stopwatch app please"), .instruction("Stopwatch app please"), "only whole-word stops")
    }

    func testBusyScreensSendInteractiveElementsFirst() {
        var elements: [PilotElement] = []
        for i in 1...50 {
            elements.append(PilotElement(id: i, role: "AXStaticText", label: "text \(i)", frame: CGRect(x: 0, y: CGFloat(i), width: 10, height: 10), source: .accessibility))
        }
        for i in 51...80 {
            elements.append(PilotElement(id: i, role: "AXButton", label: "button \(i)", frame: CGRect(x: 20, y: CGFloat(i), width: 10, height: 10), source: .accessibility))
        }
        for i in 81...95 {
            elements.append(PilotElement(id: i, role: "AXApplicationDockItem", label: "app \(i)", frame: CGRect(x: 40, y: CGFloat(i), width: 10, height: 10), source: .accessibility))
        }
        let scene = PilotScene(appName: "YouTube", elements: elements)
        let picked = scene.prioritized(limit: 60)
        XCTAssertEqual(picked.count, 60)
        XCTAssertEqual(picked.filter { $0.role == "AXButton" }.count, 30, "every button kept")
        XCTAssertEqual(picked.filter { $0.role == "AXApplicationDockItem" }.count, 8)
        XCTAssertEqual(picked.map(\.id), picked.map(\.id).sorted(), "kept in screen order")
        XCTAssertEqual(scene.promptLines(frame: nil).split(separator: "\n").count, 88, "every control and text, and 8 of the 15 Dock items")
    }

    func testToggleStateIsShownToTheModel() {
        let scene = PilotScene(appName: "Settings", elements: [
            PilotElement(id: 1, role: "AXCheckBox", label: "Captions", frame: CGRect(x: 0, y: 0, width: 10, height: 10), source: .accessibility, isOn: true),
            PilotElement(id: 2, role: "AXCheckBox", label: "Autoplay", frame: CGRect(x: 0, y: 20, width: 10, height: 10), source: .accessibility, isOn: false)
        ])
        let lines = scene.promptLines(frame: nil)
        XCTAssertTrue(lines.contains("@1 checkbox \"Captions\" [on]"))
        XCTAssertTrue(lines.contains("@2 checkbox \"Autoplay\" [off]"))
    }

}

// MARK: - Round 3: markup, questions, memory, stops

final class PilotRoundThreeTests: XCTestCase {

    func testStopPhrasesDontTurnIntoTasks() {
        XCTAssertEqual(PilotUtterance.classify("Stop playing this"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("Never mind just stop that let's go"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("Can you wait"), .stop(rest: nil))
        XCTAssertEqual(PilotUtterance.classify("wait, go back to the start"), .stop(rest: "go back to the start"))
        XCTAssertEqual(PilotUtterance.classify("Open the stopwatch app"), .instruction("Open the stopwatch app"))
    }

    @MainActor
    func testSessionHistoryKeepsWhatWasDone() {
        let entry = PilotController.historyEntry(
            request: "add a note about YouTube",
            actions: [PilotController.historyText(.click(.element(12), button: .left, count: 1)), PilotController.historyText(.type("Notes: YouTube failed", into: nil))],
            outcome: "done"
        )
        XCTAssertTrue(entry.contains("User: add a note about YouTube"))
        XCTAssertTrue(entry.contains("typed “Notes: YouTube failed”"))
        XCTAssertTrue(entry.contains("→ done"))
    }

    @MainActor
    func testExplicitMoveHoversSoControlsAppear() async {
        let input = FakeInput()
        let executor = PilotExecutor(input: input, presenter: nil, system: nil)
        executor.safetyChecksEnabled = false
        _ = await executor.execute(.move(.point(CGPoint(x: 10, y: 20))))
        XCTAssertEqual(input.events, ["hover 10,20"])
    }
}

final class PilotDefaultAppTests: XCTestCase {
    func testUsesTheDefaultBrowserUnlessTheUserNamedAnother() {
        let resolve = { (name: String, request: String) in
            PilotDefaultApps.resolve(name, userRequest: request, defaultBrowser: "Phi", defaultMail: "Spark")
        }
        XCTAssertEqual(resolve("Safari", "go to youtube"), "Phi", "the model reaching for Safari gets the default")
        XCTAssertEqual(resolve("Google Chrome", "open the browser"), "Phi")
        XCTAssertEqual(resolve("browser", "open the browser"), "Phi")
        XCTAssertEqual(resolve("Safari", "open safari and go to apple.com"), "Safari", "named explicitly")
        XCTAssertEqual(resolve("mail", "check my email"), "Spark")
        XCTAssertEqual(resolve("Notes", "open notes"), "Notes")
        XCTAssertEqual(PilotDefaultApps.resolve("Safari", userRequest: "", defaultBrowser: nil, defaultMail: nil), "Safari")
    }

}

// MARK: - Speed round: caching, batches, waits

final class PilotSpeedTests: XCTestCase {

    func testAnthropicRequestsMarkCacheBreakpoints() throws {
        let provider = Provider(id: UUID(), kind: .custom, name: "Anthropic", baseURL: "https://api.anthropic.com/v1", apiFormat: .anthropic, reasoningStyle: .none)
        var cached = APIMessage(role: .assistant, text: "look")
        cached.cacheBreakpoint = true
        var request = ChatRequest(provider: provider, modelID: "claude-haiku-5-5", systemPrompt: "sys", messages: [APIMessage(role: .user, text: "hi"), cached, APIMessage(role: .user, text: "next")], effort: .none, webSearch: false, apiKey: "k", customHeaders: [])
        request.cacheSystemPrompt = true
        let body = try RequestBuilder.makeBody(for: request)
        let system = try XCTUnwrap(body["system"] as? [[String: Any]])
        XCTAssertNotNil(system.first?["cache_control"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let assistantBlocks = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertNotNil(assistantBlocks.last?["cache_control"])
        XCTAssertNil((messages[2]["content"] as? [[String: Any]])?.last?["cache_control"])
    }

    func testPlainChatRequestsAreUnchanged() throws {
        let provider = Provider(id: UUID(), kind: .custom, name: "Anthropic", baseURL: "https://api.anthropic.com/v1", apiFormat: .anthropic, reasoningStyle: .none)
        let request = ChatRequest(provider: provider, modelID: "m", systemPrompt: "sys", messages: [APIMessage(role: .user, text: "hi")], effort: .none, webSearch: false, apiKey: "k", customHeaders: [])
        let body = try RequestBuilder.makeBody(for: request)
        XCTAssertEqual(body["system"] as? String, "sys")
    }

}

@MainActor
final class PilotBatchTests: XCTestCase {

    func testWaitEndsEarlyWithSmartWait() async {
        let executor = PilotExecutor(input: FakeInput(), presenter: nil, system: nil)
        var asked: [Int] = []
        executor.smartWait = { ms in asked.append(ms) }
        let result = await executor.execute(.wait(milliseconds: 800))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(asked, [800])
        XCTAssertLessThan(result.milliseconds, 100)
    }
}

// MARK: - Reliable data entry

final class PilotDataEntryTests: XCTestCase {

    func testTypingUsesRealKeysForEveryCharacter() {
        let map = PilotKeyCombo.typingMap()
        XCTAssertNotNil(map["a"])
        XCTAssertNotNil(map[" "])
        XCTAssertNotNil(map["1"])
        if let capital = map["A"] {
            XCTAssertTrue(capital.flags.contains(.maskShift), "capitals need Shift")
            XCTAssertEqual(capital.keyCode, map["a"]?.keyCode)
        } else {
            XCTFail("capital letters should be typeable")
        }
        XCTAssertNotNil(map["@"], "symbols come from Shift or Option layers")
    }

    func testConstantlyAnimatingAreasAreIgnored() {
        var tracker = PilotAnimationTracker()
        let size = CGSize(width: 1600, height: 1000)
        let spinner = CGRect(x: 100, y: 100, width: 60, height: 60)
        for _ in 0..<25 { tracker.record([spinner], frameSize: size) }
        XCTAssertTrue(tracker.isAnimating(spinner, frameSize: size))
        XCTAssertFalse(tracker.isAnimating(CGRect(x: 800, y: 500, width: 60, height: 60), frameSize: size), "elsewhere still counts")
        XCTAssertFalse(tracker.isAnimating(CGRect(x: 0, y: 0, width: 1600, height: 1000), frameSize: size), "big changes always count")
    }

}

@MainActor
final class PilotBatchCapTests: XCTestCase {
}

@MainActor
final class PilotMemoryTests: XCTestCase {
}

// MARK: - Engine: tools, checks, numbered screenshots, thinking

final class PilotEngineTests: XCTestCase {

    func testClickAndDragChecks() {
        let area: CGFloat = 1440 * 900
        XCTAssertTrue(PilotActionCheck.clickHadEffect(at: CGPoint(x: 100, y: 100), changes: [CGRect(x: 90, y: 90, width: 40, height: 20)], screenArea: area, focusChanged: false))
        XCTAssertFalse(PilotActionCheck.clickHadEffect(at: CGPoint(x: 100, y: 100), changes: [CGRect(x: 1200, y: 800, width: 40, height: 20)], screenArea: area, focusChanged: false), "a change far away doesn't count")
        XCTAssertTrue(PilotActionCheck.clickHadEffect(at: CGPoint(x: 100, y: 100), changes: [CGRect(x: 400, y: 100, width: 900, height: 700)], screenArea: area, focusChanged: false), "a new page counts")
        XCTAssertTrue(PilotActionCheck.clickHadEffect(at: CGPoint(x: 100, y: 100), changes: [], screenArea: area, focusChanged: true))
        let stroke = (0..<10).map { CGRect(x: 100 + $0 * 30, y: 200, width: 30, height: 6) }
        XCTAssertTrue(PilotActionCheck.dragHadEffect(from: CGPoint(x: 100, y: 203), to: CGPoint(x: 400, y: 203), changes: stroke))
        XCTAssertFalse(PilotActionCheck.dragHadEffect(from: CGPoint(x: 100, y: 203), to: CGPoint(x: 400, y: 203), changes: [CGRect(x: 10, y: 10, width: 40, height: 40)]), "a toolbar flicker isn't a stroke")
        // A shape tool: dragging corner to corner draws an oval whose outline misses the diagonal.
        let oval = [CGRect(x: 100, y: 100, width: 200, height: 8), CGRect(x: 100, y: 292, width: 200, height: 8),
                    CGRect(x: 100, y: 100, width: 8, height: 200), CGRect(x: 292, y: 100, width: 8, height: 200)]
        XCTAssertFalse(PilotActionCheck.dragHadEffect(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 300), changes: Array(oval.prefix(1))))
        XCTAssertTrue(PilotActionCheck.dragHadEffect(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 300), changes: [CGRect(x: 100, y: 100, width: 200, height: 200)]), "the shape's area changed")
        // A curved freehand path.
        let curve = (0...8).map { CGPoint(x: 100 + CGFloat($0) * 20, y: 200 + 40 * sin(CGFloat($0) / 2)) }
        XCTAssertTrue(PilotActionCheck.dragHadEffect(along: curve, changes: curve.map { CGRect(x: $0.x - 12, y: $0.y - 12, width: 24, height: 24) }))
    }

    func testAnthropicThinkingFieldsPerModel() {
        XCTAssertEqual((AnthropicThinking.off.fields(for: "claude-sonnet-5-5")["thinking"] as? [String: String])?["type"], "between_tools")
        XCTAssertEqual((AnthropicThinking.off.fields(for: "claude-haiku-5-5")["thinking"] as? [String: String])?["type"], "disabled")
        XCTAssertNil(AnthropicThinking.off.fields(for: "claude-opus-5-5")["thinking"])
        for model in ["claude-sonnet-5-6", "claude-opus-5-6"] {
            XCTAssertNil(AnthropicThinking.off.fields(for: model)["thinking"])
            XCTAssertEqual((AnthropicThinking.off.fields(for: model)["output_config"] as? [String: String])?["effort"], "low")
        }
        XCTAssertEqual((AnthropicThinking.off.fields(for: "claude-opus-5-5")["output_config"] as? [String: String])?["effort"], "low")
        let low = AnthropicThinking.adaptive(effort: "low").fields(for: "claude-haiku-5-5")
        XCTAssertEqual((low["thinking"] as? [String: String])?["type"], "adaptive")
        XCTAssertEqual((low["output_config"] as? [String: String])?["effort"], "low")
    }

    func testNumberedScreenshotRenders() throws {
        let size = CGSize(width: 1440, height: 900)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1440, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.setFillColor(CGColor(gray: 0.95, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let image = try XCTUnwrap(context.makeImage())
        let frame = PilotFrame(image: image, capturedAt: Date(), sequence: 1, displayID: 0, displayBounds: CGRect(origin: .zero, size: size))
        let marks = [PilotFrameEncoder.Mark(id: 7, frame: CGRect(x: 100, y: 100, width: 120, height: 30)), PilotFrameEncoder.Mark(id: 12, frame: CGRect(x: 400, y: 300, width: 60, height: 60), selected: true)]
        let plain = try XCTUnwrap(PilotFrameEncoder.encode(frame))
        let numbered = try XCTUnwrap(PilotFrameEncoder.encode(frame, marks: marks))
        XCTAssertEqual(numbered.pixelSize, CGSize(width: 1024, height: 640))
        XCTAssertNotEqual(plain.jpeg, numbered.jpeg, "tags were drawn")
        if let folder = ProcessInfo.processInfo.environment["PILOT_TEST_OUTPUT"] {
            try numbered.jpeg.write(to: URL(fileURLWithPath: folder).appendingPathComponent("numbered.jpg"))
        }
    }
}

@MainActor
final class PilotToolBrainTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubSSEProtocol.replies = []
        StubSSEProtocol.requests = []
    }

}

final class PilotLayoutTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testReplyCardStaysSmall() {
        let short = PilotLayout.bubbleSize(for: "Yes, that's the mute button.")
        XCTAssertLessThan(short.width, PilotLayout.bubbleMaxWidth)
        let long = PilotLayout.bubbleSize(for: String(repeating: "word ", count: 80))
        XCTAssertLessThanOrEqual(long.width, PilotLayout.bubbleMaxWidth + 2)
        XCTAssertGreaterThan(long.height, short.height)
    }

    func testReplyCardAvoidsWhatMatters() {
        let capsule = CGRect(x: 610, y: 30, width: 220, height: 80)
        let size = CGSize(width: 260, height: 60)
        let free = PilotLayout.bubbleOrigin(size: size, display: display, capsule: capsule, near: nil, avoid: [])
        XCTAssertFalse(CGRect(origin: free, size: size).intersects(capsule), "never on the capsule")
        // Something important right under the capsule pushes the card elsewhere.
        let busy = CGRect(x: 500, y: 110, width: 440, height: 200)
        let moved = PilotLayout.bubbleOrigin(size: size, display: display, capsule: capsule, near: nil, avoid: [busy])
        XCTAssertFalse(CGRect(origin: moved, size: size).intersects(busy))
        XCTAssertTrue(display.contains(CGRect(origin: moved, size: size)))
    }

    func testCapsuleStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 560, height: 230)
        let clamped = PilotLayout.clampCapsuleOrigin(CGPoint(x: -900, y: 2000), windowSize: size, screen: screen)
        let visible = PilotLayout.capsuleVisibleRect(windowFrame: CGRect(origin: clamped, size: size))
        XCTAssertTrue(screen.contains(visible))
    }

    func testDrawingHitAreasIncludeLabels() {
        let box = PilotLayout.hitRect(for: .box(CGRect(x: 100, y: 100, width: 50, height: 50)), label: "Mute")
        XCTAssertTrue(box.contains(CGPoint(x: 125, y: 80)), "the label above the box")
        XCTAssertFalse(box.contains(CGPoint(x: 400, y: 400)))
        let arrow = PilotLayout.hitRect(for: .arrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 200, y: 120)), label: nil)
        XCTAssertTrue(arrow.contains(CGPoint(x: 200, y: 120)))
    }

    func testFullScreenMeansCoveringTheDisplay() {
        XCTAssertTrue(PilotLayout.covers(display, display))
        XCTAssertFalse(PilotLayout.covers(CGRect(x: 0, y: 25, width: 1440, height: 875), display), "a maximised window under the menu bar isn't full screen")
    }
}

final class PilotSpeedFixTests: XCTestCase {

    func testPlayingVideoCountsAsBackgroundMotion() {
        var tracker = PilotAnimationTracker()
        let size = CGSize(width: 1600, height: 1000)
        let video = CGRect(x: 60, y: 80, width: 1200, height: 720)
        for _ in 0..<PilotAnimationTracker.window { tracker.record([video], frameSize: size) }
        XCTAssertTrue(tracker.isAnimating(video, frameSize: size))
        XCTAssertGreaterThan(tracker.steadilyChangingFraction, 0.4)
        XCTAssertFalse(tracker.isAnimating(CGRect(x: 0, y: 0, width: 1600, height: 1000), frameSize: size), "a new page still counts")
    }

    func testABigPageLoadStillCounts() {
        var tracker = PilotAnimationTracker()
        let size = CGSize(width: 1600, height: 1000)
        let area = CGRect(x: 60, y: 80, width: 1200, height: 720)
        let spinner = CGRect(x: 1500, y: 900, width: 40, height: 40)
        for index in 0..<PilotAnimationTracker.window { tracker.record(index % 6 == 0 ? [area] : [spinner], frameSize: size) }
        XCTAssertFalse(tracker.isAnimating(area, frameSize: size))
    }
}

final class PilotSessionSweepTests: XCTestCase {

    func testPauseIsAnActionWhenIdle() {
        XCTAssertTrue(PilotUtterance.isMediaCommand("Pause"))
        XCTAssertTrue(PilotUtterance.isMediaCommand("pause the video"))
        XCTAssertFalse(PilotUtterance.isMediaCommand("never mind"))
    }

}

final class PilotNavigationRoundTests: XCTestCase {

    func testBigRepaintsShrinkToWhatReallyChanged() {
        let size = CGSize(width: 1280, height: 800)
        let page = CGRect(x: 60, y: 60, width: 1200, height: 740)
        XCTAssertTrue(PilotChangeGrid.refine(page, changedCells: [], frameSize: size).isEmpty, "nothing really changed")
        let parts = PilotChangeGrid.refine(page, changedCells: [5 * PilotChangeGrid.columns + 10], frameSize: size)
        XCTAssertEqual(parts.count, 1)
        XCTAssertTrue(page.contains(parts[0]))
        let small = CGRect(x: 100, y: 100, width: 20, height: 20)
        XCTAssertEqual(PilotChangeGrid.refine(small, changedCells: [], frameSize: size), [small], "small changes are kept as reported")
        XCTAssertEqual(PilotChangeGrid.changedCells([10, 10], [10, 15]), [1])
    }

    func testLumaGridReadsBrightness() {
        let width = 64, height = 40
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) { bytes[i] = 200; bytes[i + 1] = 200; bytes[i + 2] = 200 }
        let grid = bytes.withUnsafeBufferPointer { PilotChangeGrid.luma($0.baseAddress!, width: width, height: height, bytesPerRow: width * 4) }
        XCTAssertEqual(grid.count, PilotChangeGrid.columns * PilotChangeGrid.rows)
        XCTAssertEqual(grid.first ?? 0, 200, accuracy: 0.01)
    }

    func testOnlyLargeSteadyAreasCountAsVideo() {
        var tracker = PilotAnimationTracker()
        let size = CGSize(width: 1600, height: 1000)
        let clock = CGRect(x: 1400, y: 100, width: 60, height: 40)
        for _ in 0..<PilotAnimationTracker.window { tracker.record([clock], frameSize: size) }
        XCTAssertFalse(tracker.isInLargeSteadyArea(CGPoint(x: 1420, y: 110), frameSize: size), "a ticking clock isn't a video")
        var video = PilotAnimationTracker()
        let player = CGRect(x: 100, y: 100, width: 800, height: 450)
        for _ in 0..<PilotAnimationTracker.window { video.record([player], frameSize: size) }
        XCTAssertTrue(video.isInLargeSteadyArea(CGPoint(x: 400, y: 300), frameSize: size))
    }

    func testSpotlightUsesTheF4KeyWhenTheShortcutIsOff() {
        let off: [String: Any] = ["64": ["enabled": 0, "value": ["parameters": [32, 49, 1_048_576]]]]
        XCTAssertNil(PilotSpotlight.shortcut(in: off), "⌘Space belongs to another launcher")
        XCTAssertEqual(PilotSpotlight.spotlightKey.keyCode, 177)
        let custom: [String: Any] = ["64": ["enabled": 1, "value": ["parameters": [32, 49, 1_572_864]]]]
        XCTAssertEqual(PilotSpotlight.shortcut(in: custom)?.flags, [.maskCommand, .maskAlternate])
    }

    func testSpotlightPanelIsRecognised() {
        let bar = CGSize(width: 640, height: 57)
        XCTAssertTrue(PilotSpotlight.isSearchPanel(bundleID: "com.apple.campo", layer: 23, alpha: 1, size: bar), "macOS 27: owned by Siri")
        XCTAssertTrue(PilotSpotlight.isSearchPanel(bundleID: "com.apple.Spotlight", layer: 23, alpha: 1, size: bar))
        XCTAssertFalse(PilotSpotlight.isSearchPanel(bundleID: "com.apple.campo", layer: 23, alpha: 0, size: bar), "hidden")
        XCTAssertFalse(PilotSpotlight.isSearchPanel(bundleID: "com.command.app", layer: 9, alpha: 1, size: CGSize(width: 750, height: 475)), "the user's own launcher")
    }

    func testSpotlightShortcutModifiers() {
        XCTAssertEqual(PilotSpotlight.flags(fromModifierMask: 1_048_576), .maskCommand)
        XCTAssertEqual(PilotSpotlight.flags(fromModifierMask: 1_572_864), [.maskCommand, .maskAlternate])
    }
}

final class PilotSweepFixTests: XCTestCase {
}

final class PilotSettingsTests: XCTestCase {
    /// Settings saved by older versions name engines and choices that are gone.
    func testOldSettingsStillLoad() throws {
        let old = #"{"brain":"lumenModel","geminiModel":"x","useToolCalling":true,"claudeThinking":"off","claudeModel":"claude-opus-5-5","holdToTalk":true,"safetyPauses":false}"#
        let settings = try JSONDecoder().decode(PilotSettings.self, from: Data(old.utf8))
        XCTAssertEqual(settings.claudeModel, "claude-opus-5-5")
        XCTAssertEqual(settings.listening, .whileHeld)
        XCTAssertFalse(settings.safetyPauses)
    }
}

final class PilotSweepRoundTwoTests: XCTestCase {
    func testStageManagerThumbnailsAreNotWindows() {
        XCTAssertTrue(PilotWindows.isStageThumbnail(CGRect(x: -178, y: 406, width: 125, height: 118)), "as listed on this Mac")
        XCTAssertFalse(PilotWindows.isStageThumbnail(CGRect(x: 600, y: 160, width: 232, height: 408)), "Calculator")
        XCTAssertFalse(PilotWindows.isStageThumbnail(CGRect(x: 83, y: 89, width: 1208, height: 758)))
    }

    func testBrowserSidebarAloneLeavesThePageUndescribed() {
        let window = CGRect(x: 83, y: 89, width: 1208, height: 758)
        func element(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 60) -> PilotElement {
            PilotElement(id: 1, role: "AXButton", label: "b", frame: CGRect(x: x, y: y, width: width, height: 20), source: .accessibility)
        }
        let sidebar = PilotScene(appName: "Phi", elements: (0..<13).map { element(95, 100 + CGFloat($0) * 55) }, windowFrame: window)
        XCTAssertTrue(sidebar.leavesWindowUndescribed)
        let page = PilotScene(appName: "Phi", elements: (0..<13).map { element(95, 100 + CGFloat($0) * 55, 1100) }, windowFrame: window)
        XCTAssertFalse(page.leavesWindowUndescribed)
        XCTAssertFalse(PilotScene(appName: "App", elements: []).leavesWindowUndescribed, "no window to judge")
    }

    func testTextMatchIgnoresFormatting() {
        XCTAssertTrue(PilotTextMatch.contains("1,234×56 = 69,104", "1234"))
        XCTAssertTrue(PilotTextMatch.contains("Sydney Opera\nHouse", "sydney opera house"))
        XCTAssertFalse(PilotTextMatch.contains("12", "1234"))
        XCTAssertTrue(PilotTextMatch.contains("$1,994", "$"))
        XCTAssertFalse(PilotTextMatch.contains("free", "$"))
    }

    func testInterjections() {
        XCTAssertTrue(PilotUtterance.isInterjection("Yo."))
        XCTAssertFalse(PilotUtterance.isInterjection("that one"))
    }
}

// MARK: - Replays of the 13:09 session on 17 December

/// Each of these went wrong on the user's screen. They replay what happened, without a screen.
@MainActor
final class PilotReplayTests: XCTestCase {
    func testAnswerKeepsWhatTheUserAddedWhilePilotWorked() {
        var thread = PilotTaskThread()
        _ = thread.begin("Start a new game with a bop", isAnswer: false)
        thread.add(["Beat the ball"])
        thread.add(["Quit this browser and open drawer"])
        thread.asked("I can't find an app called Drawer. Which app do you want opened?")
        let task = thread.begin("Draw DRAW", isAnswer: true)
        XCTAssertTrue(task.contains("Quit this browser and open drawer"), "Pilot went back to chess without this")
        XCTAssertTrue(task.contains("Which app do you want opened?"))
        XCTAssertTrue(task.hasSuffix("The user answered: Draw DRAW"))
        XCTAssertEqual(PilotPrompt.latestRequest(in: task), "Draw DRAW")
        XCTAssertEqual(thread.begin("File, new", isAnswer: false), "File, new", "a new request starts clean")
    }

    func testDrawsColourControlsReachTheModel() {
        // Draw with a shape selected: greyed-out alignment buttons first, fill and stroke last.
        var elements: [PilotElement] = []
        func add(_ role: String, _ label: String, enabled: Bool = true) {
            elements.append(PilotElement(id: elements.count + 1, role: role, label: label, frame: CGRect(x: 0, y: elements.count, width: 10, height: 10), source: .accessibility, isEnabled: enabled))
        }
        for i in 1...30 { add("AXButton", "Toolbar \(i)") }
        for i in 1...9 { add("AXButton", "Align \(i)", enabled: false) }
        for _ in 1...8 { add("AXButton", "") }
        for i in 1...35 { add("AXTextField", "Number \(i)") }
        add("AXColorWell", "Fill")
        add("AXColorWell", "")
        add("AXButton", "Stroke")
        for i in 1...16 { add("AXApplicationDockItem", "App \(i)") }
        XCTAssertEqual(elements.count, 101)
        let scene = PilotScene(appName: "Draw", elements: elements)
        let sent = scene.prioritized(limit: scene.promptLimit)
        XCTAssertTrue(sent.contains { $0.label == "Fill" })
        XCTAssertTrue(sent.contains { $0.label == "Stroke" })
        XCTAssertTrue(sent.contains { $0.role == "AXColorWell" && $0.label.isEmpty }, "nameless colour wells matter")
        // Even on a tighter list, what's left out is what can't be used.
        let tight = scene.prioritized(limit: 76)
        XCTAssertTrue(tight.contains { $0.label == "Stroke" })
        XCTAssertFalse(tight.contains { !$0.isEnabled })
    }

    func testOldPageIsntTakenForTheNewOne() {
        // chess.com: 29 ms into the wait the window had redrawn but still showed "chest".
        XCTAssertNil(PilotPageLoad.arrival(titleBefore: "chest", titleNow: "chest", redrawn: 0.9, sinceLeaving: 0.6, isAddress: true))
        XCTAssertNil(PilotPageLoad.arrival(titleBefore: "chest", titleNow: "chess.com", redrawn: 0.9, sinceLeaving: 1, isAddress: true), "a bare address is still loading")
        XCTAssertNotNil(PilotPageLoad.arrival(titleBefore: "chest", titleNow: "Chess.com - Play Chess Online", redrawn: 0, sinceLeaving: 0.4, isAddress: true))
        XCTAssertNotNil(PilotPageLoad.arrival(titleBefore: "Shop", titleNow: "Shop", redrawn: 0.6, sinceLeaving: 2.5, isAddress: true), "a site that keeps its title")
        XCTAssertNotNil(PilotPageLoad.arrival(titleBefore: "Shop", titleNow: "Shop", redrawn: 0.6, sinceLeaving: 0.4, isAddress: false), "Return in a page")
        XCTAssertNil(PilotPageLoad.arrival(titleBefore: "Shop", titleNow: "Shop", redrawn: 0.1, sinceLeaving: 4, isAddress: true))
    }

    func testMisheardAppNameSuggestsTheRealOne() {
        let installed = ["Draw", "Calendar", "Notes", "Phi", "Preview", "Calculator"]
        XCTAssertEqual(PilotApps.closest(to: "Drawer", among: installed), ["Draw"])
        XCTAssertEqual(PilotApps.closest(to: "Calender", among: installed), ["Calendar"])
        XCTAssertEqual(PilotApps.closest(to: "Photoshop", among: installed), [])
    }

    func testStopRightAfterStoppingIsntARequest() {
        for stop in ["Stop", "stop it", "ok just stop"] { XCTAssertTrue(PilotUtterance.isBareStop(stop), stop) }
        for other in ["stop the video", "pause", "please"] { XCTAssertFalse(PilotUtterance.isBareStop(other), other) }
    }
}

@MainActor
final class PilotSessionLogTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-log-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func element(_ id: Int, _ role: String, _ label: String, x: CGFloat = 10) -> PilotElement {
        PilotElement(id: id, role: role, label: label, frame: CGRect(x: x, y: 10, width: 20, height: 20), source: .accessibility)
    }

    private let frame = PilotEncodedFrame(jpeg: Data([0xFF, 0xD8, 0xFF]), pixelSize: CGSize(width: 1000, height: 600), displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 600), capturedAt: Date(), sequence: 1)

    /// Outside developer mode a session is followed as usual, but nothing at all is written.
    func testASessionLogThatKeepsNothingWritesNothing() throws {
        let log = try XCTUnwrap(PilotSessionLog(keeps: false, header: ["Test"], in: folder))
        let recorder = PilotSessionRecorder(log: log)
        let scene = PilotScene(appName: "Draw", elements: [element(23, "AXButton", "Pencil (P)")])
        recorder.begin("draw a figure", source: "voice", task: "draw a figure", isAnswer: false)
        recorder.beginStep(1, scene: scene, frame: frame)
        recorder.input(system: "SYSTEM", text: "EXACT MODEL TEXT", thinking: "Medium")
        recorder.end("done")
        recorder.finishSession(reason: "test")
        log.close(reason: "test")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testLookOptionsAreOffByDefault() {
        let settings = PilotSettings()
        XCTAssertFalse(settings.cursorEffects)
        XCTAssertFalse(settings.edgeGlow)
        XCTAssertFalse(settings.hideFromCaptures)
        XCTAssertFalse(settings.showTimings)
    }

    func testShortLogTellsTheStoryAndDetailsHoldTheRest() throws {
        let log = try XCTUnwrap(PilotSessionLog(header: ["Test"], in: folder))
        let recorder = PilotSessionRecorder(log: log)
        let scene = PilotScene(appName: "Draw", elements: [element(23, "AXButton", "Pencil (P)")] + (100...220).map { element($0, "AXButton", "Control \($0)") })
        recorder.begin("draw a figure", source: "voice", task: "Start a game\nThe user answered: draw a figure", isAnswer: true)
        for turn in 1...2 {
            recorder.beginStep(turn, scene: scene, frame: frame)
            recorder.input(system: "SYSTEM", text: "EXACT MODEL TEXT", thinking: "Medium")
            let command = PilotCommand.click(.element(23), button: .left, count: 1)
            let (text, key) = PilotSessionRecorder.describe(command, scene: scene, frame: frame)
            recorder.action(text, result: PilotCommandResult(command: command, succeeded: true, detail: nil, milliseconds: 200, evidence: "the screen changed where it clicked"), key: key)
            recorder.timing(PilotTurnTiming(turn: turn, observeMs: 100, firstTokenMs: 900, firstCommandMs: 900, modelMs: 2000, executeMs: 200, commands: 1, thinkingMs: 700))
        }
        recorder.added("make it colourful", source: "voice")
        recorder.beginStep(3, scene: scene, frame: frame)
        recorder.end("STOPPED by the stop button")
        recorder.finishSession(reason: "test")
        log.close(reason: "test")

        let short = try String(contentsOf: log.url, encoding: .utf8)
        XCTAssertTrue(short.contains("The user answered: draw a figure"), "the task the model really got")
        XCTAssertTrue(short.contains("click @23 = button “Pencil (P)”"))
        XCTAssertTrue(short.contains("the screen changed where it clicked"))
        XCTAssertTrue(short.contains("already done in step 1"))
        XCTAssertTrue(short.contains("NOT sent)"))
        XCTAssertTrue(short.contains("thinking 0.70 s"))
        XCTAssertTrue(short.contains("CUT OFF"))
        XCTAssertTrue(short.contains("STOPPED by the stop button"))
        XCTAssertTrue(short.contains("1 repeated"))
        XCTAssertFalse(short.contains("EXACT MODEL TEXT"), "belongs in the details")
        XCTAssertFalse(short.contains("Control 150"))

        let step = try String(contentsOf: log.detailsFolder.appendingPathComponent("step-001.txt"), encoding: .utf8)
        XCTAssertTrue(step.contains("EXACT MODEL TEXT"))
        XCTAssertTrue(step.contains("CONTROLS THE MODEL WAS NOT SENT"))
        XCTAssertEqual(try Data(contentsOf: log.detailsFolder.appendingPathComponent("step-001.jpg")), frame.jpeg)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.detailsFolder.path)[.posixPermissions] as? Int, 0o700)
    }

    func testRedrawnLineCountsAsARepeat() {
        let first = PilotSessionRecorder.ActionKey(kind: "drag", points: [CGPoint(x: 506, y: 190), CGPoint(x: 452, y: 320)])
        let again = PilotSessionRecorder.ActionKey(kind: "drag", points: [CGPoint(x: 506, y: 190), CGPoint(x: 452, y: 318)])
        let other = PilotSessionRecorder.ActionKey(kind: "drag", points: [CGPoint(x: 506, y: 190), CGPoint(x: 600, y: 320)])
        XCTAssertTrue(again.isRepeat(of: first))
        XCTAssertFalse(other.isRepeat(of: first))
    }

    func testCodesAreMaskedButCoordinatesArent() {
        let text = "@4 text \"Verification Code\" (812,40)\n@5 text \"Acme: 482913\" (1002,357)\n@6 text \"123-456\" (10,20)"
        let masked = PilotLogPrivacy.masked(text)
        XCTAssertFalse(masked.contains("482913"))
        XCTAssertFalse(masked.contains("123-456"))
        XCTAssertTrue(masked.contains("(1002,357)"))
        XCTAssertEqual(PilotLogPrivacy.masked("Total 482913"), "Total 482913", "no code mentioned")
    }

    func testOnlyOldDetailsFoldersAreDeleted() throws {
        let fm = FileManager.default
        for name in ["Skyfall old details", "Skyfall new details", "Something else"] {
            try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data().write(to: folder.appendingPathComponent("Skyfall old.txt"))
        let longAgo = Date().addingTimeInterval(-8 * 86_400)
        for name in ["Skyfall old details", "Something else", "Skyfall old.txt"] {
            try fm.setAttributes([.creationDate: longAgo], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        PilotSessionLog.removeOldDetails(in: folder)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).sorted(), ["Skyfall new details", "Skyfall old.txt", "Something else"])
    }
}
