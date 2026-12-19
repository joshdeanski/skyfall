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
            ("tall", NSSize(width: SettingsWindowController.width, height: 900))
        ]
        for (name, size) in sizes {
            for section in SettingsSection.allCases {
                let model = SettingsModel()
                model.open(section)
                let png = try draw(SkyfallSettingsView(model: model), size: size)
                try png.write(to: out.appendingPathComponent("settings-\(section.rawValue)-\(name).png"))
            }
        }
    }

    /// The real window, as `SettingsWindowController` makes it (toolbar and window buttons included),
    /// placed far off screen: each section, after going back and forth, and while being resized.
    func testDrawsTheRealWindowWithItsToolbar() throws {
        guard let folder = ProcessInfo.processInfo.environment["SKYFALL_SETTINGS_PICTURES"] else { throw XCTSkip("only on request") }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let model = SettingsModel()
        let window = SettingsWindowController.makeWindow(model: model)
        // The first section's name from the start, not "Untitled".
        XCTAssertEqual(window.title, SettingsSection.general.title)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() { for _ in 0..<6 { RunLoop.main.run(until: Date().addingTimeInterval(0.08)) } }
        func picture(_ name: String) throws {
            settle()
            let frameView = try XCTUnwrap(window.contentView?.superview)
            let rep = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("window-\(name).png"))
        }
        func buttonCentres() -> [CGFloat] {
            [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
                window.standardWindowButton(type).map { $0.convert($0.bounds, to: nil).midY }
            }
        }
        for section in SettingsSection.allCases {
            model.open(section)
            try picture(section.rawValue)
        }
        // The sidebar is a real list with a row for each section, and the title is the section's.
        func tables(in view: NSView) -> [NSTableView] { (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables) }
        let rows = tables(in: try XCTUnwrap(window.contentView)).map(\.numberOfRows)
        XCTAssertTrue(rows.contains(SettingsSection.allCases.count), "sidebar rows: \(rows)")
        XCTAssertEqual(window.title, SettingsSection.look.title)
        model.goBack()
        try picture("after-back")
        XCTAssertEqual(model.section, .voice)
        XCTAssertTrue(model.canGoForward)
        model.goForward()
        XCTAssertEqual(model.section, .look)
        // The window's buttons stay put however the window is sized, and only its height changes.
        settle()
        let before = buttonCentres()
        var heights: Set<CGFloat> = []
        for step in 0..<12 {
            var frame = window.frame
            frame.size.width = SettingsWindowController.minimumSize.width + CGFloat(step * 37)
            frame.size.height = SettingsWindowController.minimumSize.height + 60 + CGFloat(step * 23)
            window.setFrame(frame, display: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            buttonCentres().forEach { heights.insert((window.frame.height - $0).rounded()) }
            XCTAssertEqual(window.contentRect(forFrameRect: window.frame).width, SettingsWindowController.width)
        }
        XCTAssertEqual(heights.count, 1, "window buttons moved while resizing: \(heights.sorted()) (started at \(before))")
        try picture("resized")
        // The sidebar can't be dragged wider or narrower.
        func splitViews(in view: NSView) -> [NSSplitView] { ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap(splitViews) }
        let split = try XCTUnwrap(splitViews(in: try XCTUnwrap(window.contentView)).first)
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        XCTAssertEqual(sidebar.frame.width, SkyfallSettingsView.sidebarWidth, accuracy: 0.5)
        // The divider takes no clicks or drags, and the window doesn't go full screen.
        XCTAssertTrue(split.hasFixedDividers)
        // Nothing to click on where the divider is.
        let divider = NSPoint(x: sidebar.frame.maxX + split.dividerThickness / 2, y: split.bounds.midY)
        XCTAssertFalse(split.hitTest(split.convert(divider, to: split.superview)) === split)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone))
        XCTAssertFalse(window.collectionBehavior.contains(.fullScreenPrimary))
        for position in [150.0, 400.0, 0.0] {
            split.setPosition(position, ofDividerAt: 0)
            settle()
            XCTAssertEqual(sidebar.frame.width, SkyfallSettingsView.sidebarWidth, accuracy: 0.5, "after dragging to \(position)")
        }
    }

    /// The sidebar's rows as they're laid out, since a picture of the window leaves its list out.
    func testDrawsTheSidebarRows() throws {
        guard let folder = ProcessInfo.processInfo.environment["SKYFALL_SETTINGS_PICTURES"] else { throw XCTSkip("only on request") }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [false, true] {
            let rows = VStack(alignment: .leading, spacing: 4) {
                ForEach(SettingsSection.allCases) { section in
                    Label { Text(section.title) } icon: { SettingsIconTile(section: section) }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(section == .general ? Color.primary.opacity(0.1) : .clear))
                }
            }
            .padding(12)
            .frame(width: SkyfallSettingsView.sidebarWidth, height: 180, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
            try draw(rows, size: NSSize(width: SkyfallSettingsView.sidebarWidth, height: 180))
                .write(to: out.appendingPathComponent("sidebar-\(dark ? "dark" : "light").png"))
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
