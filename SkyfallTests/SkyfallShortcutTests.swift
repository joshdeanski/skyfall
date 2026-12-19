import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Skyfall

/// The shortcut that opens and closes Skyfall: which ones Settings takes, which it turns down, and
/// that the one chosen is kept.
@MainActor
final class SkyfallShortcutTests: XCTestCase {
    private typealias Shortcut = PilotHotKey.Shortcut

    private func key(_ code: Int, _ flags: NSEvent.ModifierFlags) -> Shortcut {
        Shortcut(keyCode: UInt16(code), flags: flags)
    }

    func testTheDefaultIsControlOptionSpace() {
        XCTAssertEqual(Shortcut.default, key(kVK_Space, [.control, .option]))
        XCTAssertEqual(Shortcut.default.displayString, "⌃⌥Space")
        XCTAssertNil(Shortcut.default.refusal(reserved: []))
    }

    func testModifiersAreShownInMacOrder() {
        XCTAssertEqual(key(kVK_Space, [.command, .shift, .option, .control]).displayString, "⌃⌥⇧⌘Space")
        XCTAssertEqual(key(kVK_F5, [.control]).displayString, "⌃F5")
        XCTAssertEqual(key(kVK_Return, [.command, .option]).displayString, "⌥⌘↩")
    }

    func testTakesShortcutsWithCommandControlOrOption() {
        let taken = [
            key(kVK_ANSI_K, [.control, .option]),
            key(kVK_ANSI_K, [.control]),
            key(kVK_ANSI_S, [.control, .command]),
            key(kVK_ANSI_P, [.option, .command]),
            key(kVK_Space, [.option]),
            key(kVK_Space, [.shift, .command]),
            key(kVK_F5, [.command]),
            key(kVK_Return, [.control, .shift])
        ]
        for shortcut in taken {
            XCTAssertNil(shortcut.refusal(reserved: []), shortcut.displayString)
        }
    }

    func testNeedsCommandControlOrOption() {
        XCTAssertEqual(key(kVK_ANSI_K, []).refusal(reserved: []), .needsModifier)
        XCTAssertEqual(key(kVK_ANSI_K, [.shift]).refusal(reserved: []), .needsModifier)
        XCTAssertEqual(key(kVK_Space, [.shift]).refusal(reserved: []), .needsModifier)
    }

    /// A function key works on its own: it never fires while typing.
    func testAFunctionKeyNeedsNothingElse() {
        XCTAssertNil(key(kVK_F5, []).refusal(reserved: []))
    }

    func testNeverCommandSpace() {
        XCTAssertEqual(key(kVK_Space, [.command]).refusal(reserved: []), .spotlight)
        XCTAssertEqual(key(kVK_Space, [.command]).refusal(), .spotlight)
    }

    func testNotEscOrAModifierOnItsOwn() {
        XCTAssertEqual(key(kVK_Escape, [.control]).refusal(reserved: []), .notAKey)
        XCTAssertEqual(key(kVK_Command, [.command]).refusal(reserved: []), .notAKey)
        XCTAssertEqual(key(kVK_Option, [.option, .control]).refusal(reserved: []), .notAKey)
    }

    /// ⌘1 and the like are allowed, as in other launcher apps, with a word about what other apps lose.
    func testOtherAppsCommandsAndTypingAreAllowedWithACaution() {
        for shortcut in [key(kVK_ANSI_1, [.command]), key(kVK_ANSI_K, [.command]), key(kVK_ANSI_Z, [.command, .shift]), key(kVK_ANSI_E, [.option])] {
            XCTAssertNil(shortcut.refusal(reserved: []), shortcut.displayString)
            XCTAssertNotNil(shortcut.caution, shortcut.displayString)
        }
        XCTAssertNil(key(kVK_ANSI_1, [.control]).caution)
        XCTAssertNil(key(kVK_Space, [.control, .option]).caution)
        // A function key on its own, but not a letter.
        XCTAssertNil(key(kVK_F5, []).refusal(reserved: []))
        XCTAssertEqual(key(kVK_ANSI_K, []).refusal(reserved: []), .needsModifier)
        XCTAssertEqual(key(kVK_Tab, [.command]).refusal(reserved: []), .system)
        XCTAssertEqual(key(kVK_Tab, [.command, .shift]).refusal(reserved: []), .system)
    }

    func testNotMacOSsOwnShortcuts() {
        // Carbon writes them with extra bits, such as the function key's, which don't count.
        let screenshot = Shortcut(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(cmdKey | shiftKey | 0x20000))
        XCTAssertEqual(key(kVK_ANSI_4, [.command, .shift]).refusal(reserved: [screenshot]), .system)
        XCTAssertEqual(key(kVK_Space, [.command, .control]).refusal(reserved: [key(kVK_Space, [.command, .control])]), .system)
        // Only the same keys with the same modifiers.
        XCTAssertNil(key(kVK_Space, [.command, .control, .option]).refusal(reserved: [key(kVK_Space, [.command, .control])]))
    }

    func testEveryMessageSaysWhy() {
        let refusals: [Shortcut.Refusal] = [.notAKey, .needsModifier, .spotlight, .system]
        for refusal in refusals {
            XCTAssertFalse(refusal.message("⌘C").isEmpty)
        }
        XCTAssertTrue(Shortcut.Refusal.spotlight.message("⌘Space").contains("Spotlight"))
    }

    func testTheChosenShortcutIsSavedAndShown() throws {
        let suite = "SkyfallShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(PilotSettings.load(defaults).hotKey, .default)
        var settings = PilotSettings()
        settings.hotKey = key(kVK_ANSI_K, [.control, .option])
        settings.save(defaults)
        let loaded = PilotSettings.load(defaults)
        XCTAssertEqual(loaded.hotKey, key(kVK_ANSI_K, [.control, .option]))
        XCTAssertEqual(loaded.hotKey.displayString, "⌃⌥K")
        XCTAssertEqual(PilotListening.whileHeld.title(shortcut: loaded.hotKey.displayString), "Only while I hold ⌃⌥K")
    }
}

/// The recorder in Settings, with keys pressed. Only ones it turns down, and Esc: one it takes
/// would be saved in this Mac's own Skyfall settings.
@MainActor
final class SkyfallShortcutRecorderTests: XCTestCase {
    private func press(_ code: Int, _ flags: NSEvent.ModifierFlags, _ characters: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code))!
    }

    func testTurnsDownKeysAndKeepsListeningThenEscCancels() {
        let before = PilotController.shared.settings.hotKey
        let recorder = ShortcutRecorder()
        recorder.start()
        defer { recorder.cancel() }
        XCTAssertTrue(recorder.isRecording)

        recorder.handle(press(kVK_Space, [.command], " "))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.problem, PilotHotKey.Shortcut.Refusal.spotlight.message("⌘Space"))

        recorder.handle(press(kVK_ANSI_K, [], "k"))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.problem?.contains("needs ⌘, ⌃ or ⌥"), true)

        recorder.handle(press(kVK_Escape, [], "\u{1b}"))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(recorder.problem)
        XCTAssertEqual(PilotController.shared.settings.hotKey, before)
    }
}
