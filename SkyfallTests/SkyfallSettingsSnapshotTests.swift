import AppKit
import SwiftUI
import XCTest
@testable import Skyfall

/// Pictures of the Settings window drawn off screen, to check its layout without opening it.
/// Only on request: `TEST_RUNNER_SKYFALL_SETTINGS_PICTURES=<folder to write to>`.
@MainActor
final class SkyfallSettingsSnapshotTests: XCTestCase {
    func testDrawsEachSectionAtTheDefaultSmallestAndALargerSize() throws {
        guard let folder = ProcessInfo.processInfo.environment["SKYFALL_SETTINGS_PICTURES"] else { throw XCTSkip("only on request") }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let sizes: [(String, NSSize)] = [
            ("default", SettingsWindowController.defaultSize),
            ("smallest", SettingsWindowController.minimumSize),
            ("large", NSSize(width: 1120, height: 780))
        ]
        for (name, size) in sizes {
            for section in SettingsSection.allCases {
                let model = SettingsModel()
                model.section = section
                let png = try draw(SkyfallSettingsView(model: model), size: size)
                try png.write(to: out.appendingPathComponent("settings-\(section.rawValue)-\(name).png"))
            }
        }
    }

    func testDrawsTheShortcutWhileRecordingAndTurningOneDown() throws {
        guard let folder = ProcessInfo.processInfo.environment["SKYFALL_SETTINGS_PICTURES"] else { throw XCTSkip("only on request") }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let recorder = ShortcutRecorder()
        recorder.start()
        defer { recorder.cancel() }
        let size = NSSize(width: 560, height: 160)
        try draw(Form { ShortcutRecorderRow(recorder: recorder) }.formStyle(.grouped), size: size)
            .write(to: out.appendingPathComponent("shortcut-recording.png"))
        let commandC = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil,
                                        characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
        recorder.handle(commandC)
        try draw(Form { ShortcutRecorderRow(recorder: recorder) }.formStyle(.grouped), size: size)
            .write(to: out.appendingPathComponent("shortcut-turned-down.png"))
    }

    private func draw(_ view: some View, size: NSSize) throws -> Data {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.setContentSize(size)
        defer { window.close() }
        // Let SwiftUI lay it out and draw.
        for _ in 0..<5 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        // The frame view, so the window's buttons are in the picture too.
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let rep = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
