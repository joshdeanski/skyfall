import ApplicationServices
import XCTest
@testable import Skyfall

/// Looks at what real apps tell, on request: `TEST_RUNNER_PILOT_PROBE=<file to write to>`. Opens a
/// practice page and a folder, and closes the page again.
@MainActor
final class PilotProbeTests: XCTestCase {
    func testWhatAppsTell() async throws {
        guard let out = ProcessInfo.processInfo.environment["PILOT_PROBE"] else { throw XCTSkip("only on request") }
        var lines: [String] = []
        func say(_ text: String) { lines.append(text); try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8) }
        func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
            guard let value = PilotAccessibility.copy(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        // Practice documents an earlier test left open: only ones from its own folder.
        if let editor = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first {
            for element in PilotAccessibility.copy(AXUIElementCreateApplication(editor.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                let shown = PilotAccessibility.copy(element, kAXDocumentAttribute) as? String ?? "none"
                say("TextEdit “\(PilotAccessibility.copy(element, kAXTitleAttribute) as? String ?? "?")” doc \(shown)")
                if shown.contains("/Pilot%20Tests/"), let button = child(element, kAXCloseButtonAttribute) { say("   closed: \(AXUIElementPerformAction(button, kAXPressAction as CFString).rawValue)") }
            }
            try await Task.sleep(for: .seconds(1))
            say("left: " + (PilotAccessibility.copy(AXUIElementCreateApplication(editor.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? []).map { PilotAccessibility.copy($0, kAXTitleAttribute) as? String ?? "?" }.joined(separator: ", "))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/Holiday photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let opened = NSWorkspace.shared.open(folder)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(700))
            let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first!, app = AXUIElementCreateApplication(finder.processIdentifier)
            let windows = PilotAccessibility.copy(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            say("opened \(opened): front \(PilotWindows.frontApp?.bundleIdentifier ?? "?") “\(PilotWindows.frontWindowTitle() ?? "nil")”; Finder: " + windows.map { "“\(PilotAccessibility.copy($0, kAXTitleAttribute) as? String ?? "?")” doc \(PilotAccessibility.copy($0, kAXDocumentAttribute) as? String ?? "none") \(PilotAccessibility.frame(of: $0).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "?")" }.joined(separator: " | "))
            say("   on screen: " + PilotWindows.list().map { "\($0.app) “\($0.title)”\($0.putAside ? " aside" : "")" }.joined(separator: ", "))
        }
        // Closes the folder it opened, and the ones earlier looks left behind.
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first!
        for element in PilotAccessibility.copy(AXUIElementCreateApplication(finder.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? [] where PilotAccessibility.copy(element, kAXTitleAttribute) as? String == "Holiday photos" {
            if let button = child(element, kAXCloseButtonAttribute) { say("closed: \(AXUIElementPerformAction(button, kAXPressAction as CFString).rawValue)") }
        }
    }

    /// How Notes shows its text. Makes one note of its own, and leaves it as "Skyfall practice note".
    /// It writes only where the text is known to be that note's. `TEST_RUNNER_PILOT_NOTES=<file>`.
    func testHowNotesTellsItsText() async throws {
        guard let out = ProcessInfo.processInfo.environment["PILOT_NOTES"] else { throw XCTSkip("only on request") }
        var lines: [String] = []
        func say(_ text: String) { lines.append(text); try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8) }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Notes") else { throw XCTSkip("no Notes") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration), pid = app.processIdentifier
        for _ in 0..<60 where PilotWindows.frontApp?.processIdentifier != pid { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(1))
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 1)
        func area() -> AXUIElement? {
            func first(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
                if PilotAccessibility.copy(element, kAXRoleAttribute) as? String == kAXTextAreaRole { return element }
                guard depth < 14 else { return nil }
                for child in PilotAccessibility.copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let found = first(child, depth + 1) { return found } }
                return nil
            }
            guard let window = PilotAccessibility.copy(element, kAXFocusedWindowAttribute) else { return nil }
            return first(window as! AXUIElement, 0)
        }
        /// An empty note has no value at all, but does say that it has no characters.
        func text() -> String? { area().flatMap { area in PilotAccessibility.copy(area, kAXValueAttribute) as? String ?? ((PilotAccessibility.copy(area, kAXNumberOfCharactersAttribute) as? Int) == 0 ? "" : nil) } }
        say("open note has \(text()?.count ?? -1) characters, keyboard: \(PilotFields.now().map { "area \($0.isArea) page \($0.isInPage) “\($0.name)”" } ?? "not in text")")
        func menu(_ path: [String]) async throws {
            switch PilotMenus.locate(path, in: pid) {
            case .success(let trail): say("menu \(path): \(PilotMenus.choose(trail.last!))")
            case .failure(let why): say("menu \(path) failed: \(why.reason)")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        // Greyed out when an empty one is open already, and that's just as good.
        if text() != "" { try await menu(["File", "New Note"]) }
        for _ in 0..<30 where text() != "" { try await Task.sleep(for: .milliseconds(100)) }
        if area() == nil {
            var seen = 0
            func walk(_ element: AXUIElement, _ depth: Int) {
                guard depth < 16, seen < 160 else { return }
                seen += 1
                say(String(repeating: " ", count: depth) + "\(PilotAccessibility.copy(element, kAXRoleAttribute) as? String ?? "?") focused \(PilotAccessibility.copy(element, kAXFocusedAttribute) as? Bool ?? false) editable \((PilotAccessibility.copy(element, kAXValueAttribute) as? String).map { "\($0.count) characters" } ?? "-")")
                for child in PilotAccessibility.copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth + 1) }
            }
            say("focused window: \(PilotAccessibility.copy(element, kAXFocusedWindowAttribute) != nil), main: \(PilotAccessibility.copy(element, kAXMainWindowAttribute) != nil), front: \(PilotWindows.frontApp?.localizedName ?? "?"), keyboard: \(PilotFields.now().map { "“\($0.name)” \($0.text.count)" } ?? "not in text")")
            if let window = PilotAccessibility.copy(element, kAXFocusedWindowAttribute) ?? PilotAccessibility.copy(element, kAXMainWindowAttribute) { walk(window as! AXUIElement, 0) }
        }
        guard let start = text(), start.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let box = area() else { return say("the new note isn't empty or can't be read, so nothing is written: \(text()?.count ?? -1)") }
        func insert(_ words: String) -> Int32 { AXUIElementSetAttributeValue(box, kAXSelectedTextAttribute as CFString, words as CFString).rawValue }
        func select(_ location: Int, _ length: Int) -> Int32 {
            var range = CFRange(location: location, length: length)
            return AXUIElementSetAttributeValue(box, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!).rawValue
        }
        func show(_ what: String) async throws {
            try await Task.sleep(for: .milliseconds(350))
            let now = text() ?? "nil"
            say("\(what): \(now.debugDescription) cursor \(PilotFields.now().map { "\($0.selection.location)+\($0.selection.length)" } ?? "?")")
            var range = CFRange(location: 0, length: (now as NSString).length), value: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(box, kAXAttributedStringForRangeParameterizedAttribute as CFString, AXValueCreate(.cfRange, &range)!, &value) == .success, let styled = value as? NSAttributedString {
                styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
                    say("    \((styled.string as NSString).substring(with: range).debugDescription): " + attributes.filter { !["AXForegroundColor", "AXATextAlignmentValue", "AXFont"].contains($0.key.rawValue) }.map { "\($0.key.rawValue)=\(type(of: $0.value)) \(($0.value as? NSAttributedString)?.string.debugDescription ?? "\($0.value)")" }.sorted().joined(separator: "; ") + " font \((attributes[NSAttributedString.Key("AXFont")] as? [String: Any])?["AXFontName"] ?? "")")
                }
            }
        }
        func fill() async throws {
            _ = select(0, (text()! as NSString).length); _ = insert("Shopping\nMilk\nEggs")
            _ = select(9, 9); try await menu(["Format", "Body"]); try await menu(["Format", "Bulleted List"])
            _ = select(18, 0)
        }
        let input = PilotInput()
        try await fill(); try await show("list, cursor after Eggs")
        try await input.press("return"); try await show("Return")
        try await input.type("Bread"); try await show("Bread")
        try await input.press("return"); try await input.press("return"); try await show("Return twice")
        try await fill(); _ = select(9, 9); try await menu(["Format", "Numbered List"]); try await show("numbered")
        try await fill(); _ = select(9, 9); try await menu(["Format", "Checklist"]); try await show("checklist")
        try await fill(); _ = select(13, 5); try await input.press("cmd+b"); try await show("“\nEggs” bold")
        try await fill(); _ = select(13, 5); try await input.press("backspace"); try await show("“\nEggs” taken out")
        _ = select(0, (text()! as NSString).length); _ = insert("Trip\nOne sentence. Two."); _ = select(5, 18); try await menu(["Format", "Body"]); _ = select(23, 0)
        try await show("no list"); try await input.press("return"); try await show("Return after text")
        _ = select(0, (text()! as NSString).length)
        say("\(insert("Skyfall practice note\nUsed for testing Skyfall. You can delete it."))")
        try await show("left like this")
    }
}
