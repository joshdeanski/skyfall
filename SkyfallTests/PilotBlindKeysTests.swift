import XCTest
@testable import Skyfall

final class PilotBlindKeysTests: XCTestCase {
    func testWordsAfterTabAreNeverTyped() {
        XCTAssertEqual(PilotBlindKeys.steps(for: "This is a test", isBlind: true), [.paste("This is a test")], "its first space would press a button")
        XCTAssertEqual(PilotBlindKeys.steps(for: "Plans\tSee you at six", isBlind: false), [.type("Plans"), .tab, .paste("See you at six")])
        XCTAssertEqual(PilotBlindKeys.steps(for: "garden shed\n", isBlind: false), [.type("garden shed"), .goes])
        XCTAssertEqual(PilotBlindKeys.steps(for: "One\nTwo", isBlind: false), [.paste("One\nTwo")], "Return between the lines could send the first")
        XCTAssertEqual(PilotBlindKeys.steps(for: "\t\n", isBlind: false), [.tab, .goes])
        for text in ["a b", "a\tb c", "a\tb\n", "x\ny z", "\t ", " \n"] {
            for step in PilotBlindKeys.steps(for: text, isBlind: true) { if case .type(let words) = step { XCTFail("typed “\(words)” without knowing where") } }
        }
    }

    func testKeysThatCouldPressSomething() {
        for keys in ["Return", "space", "enter", "Tab Return", "tab tab space", "cmd+Return"] { XCTAssertTrue(PilotBlindKeys.mayPress(keys, isBlind: true, hasTyped: false), keys) }
        for keys in ["Tab Return", "shift+tab space"] { XCTAssertTrue(PilotBlindKeys.mayPress(keys, isBlind: false, hasTyped: false), keys) }
        for keys in ["cmd+Return", "ctrl+enter"] {
            XCTAssertTrue(PilotBlindKeys.mayPress(keys, isBlind: false, hasTyped: true), keys)
            XCTAssertFalse(PilotBlindKeys.mayPress(keys, isBlind: false, hasTyped: false), keys)
        }
        for keys in ["Return", "space", "Left Down", "cmd+a", "Tab", "cmd+Tab"] { XCTAssertFalse(PilotBlindKeys.mayPress(keys, isBlind: false, hasTyped: true), keys) }
        XCTAssertTrue(PilotBlindKeys.movesBlindly("tab tab"))
        XCTAssertFalse(PilotBlindKeys.movesBlindly("cmd+tab"), "that's another app")
    }
}
