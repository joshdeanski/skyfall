import AppKit
import ApplicationServices
import Foundation

/// The text field that has the keyboard, as far as its app tells. Knowing it is what makes talking
/// into a document different from asking for something.
struct PilotField: Equatable, Sendable {
    var app = ""
    var pid: pid_t = 0
    /// Its label or placeholder, such as "Message Sam".
    var name = ""
    var text = ""
    /// The cursor, or what's selected, counted as NSString does.
    var selection = NSRange(location: 0, length: 0)
    /// It holds several lines.
    var isArea = true
    /// It's in a web page, or an app made of one.
    var isInPage = false
    /// What's in it is known. Some apps don't tell, and then only the screen shows there is one.
    var isReadable = true
    /// Some apps draw a list's marks without having them in the text. Where such a line begins, and
    /// its mark: "•", "2.", "☐".
    var drawnMarks: [Int: String] = [:]

    var before: String { (text as NSString).substring(to: min(selection.location, (text as NSString).length)) }
    var after: String { (text as NSString).substring(from: min(NSMaxRange(selection), (text as NSString).length)) }
    var selected: String { (text as NSString).substring(with: NSIntersectionRange(selection, NSRange(location: 0, length: (text as NSString).length))) }
    /// The line the cursor is on, up to the cursor.
    var line: String { before.components(separatedBy: CharacterSet.newlines).last ?? "" }

    /// The whole line the cursor is on.
    var lineRange: NSRange {
        let all = text as NSString, at = min(selection.location, all.length)
        let start = NSMaxRange(all.rangeOfCharacter(from: .newlines, options: .backwards, range: NSRange(location: 0, length: at))), end = all.rangeOfCharacter(from: .newlines, range: NSRange(location: at, length: all.length - at)).location
        let from = all.rangeOfCharacter(from: .newlines, options: .backwards, range: NSRange(location: 0, length: at)).location == NSNotFound ? 0 : start
        return NSRange(location: from, length: (end == NSNotFound ? all.length : end) - from)
    }
    /// The mark of the list the cursor's line belongs to, whether it's in the text or only drawn.
    var lineMark: String? { drawnMarks[lineRange.location] ?? Self.mark(of: (text as NSString).substring(with: lineRange))?.mark }
    /// There's nothing on the cursor's line yet, apart from a mark.
    var lineIsEmpty: Bool {
        let line = (text as NSString).substring(with: lineRange)
        return line.allSatisfy(\.isWhitespace) || Self.mark(of: line)?.isEmpty == true
    }
    /// Where the text really ends. After a list, some apps keep an empty line that nobody wrote.
    var end: Int {
        let length = (text as NSString).length
        guard text.last?.isNewline == true else { return length }
        var before = self
        before.selection = NSRange(location: length - 1, length: 0)
        return drawnMarks[before.lineRange.location] != nil ? length - 1 : length
    }
    /// The cursor is on that empty line, just under a list.
    var isJustUnderList: Bool { selection.length == 0 && selection.location == (text as NSString).length && end < selection.location }

    /// Part of the text as it looks, with the marks that are only drawn.
    func shown(_ range: NSRange) -> String {
        let all = text as NSString, range = NSIntersectionRange(range, NSRange(location: 0, length: all.length))
        guard !drawnMarks.isEmpty else { return all.substring(with: range) }
        var result = "", at = range.location
        for start in drawnMarks.keys.sorted() where NSLocationInRange(start, range) || start == NSMaxRange(range) && range.length > 0 && start < all.length {
            result += all.substring(with: NSRange(location: at, length: start - at)) + drawnMarks[start]! + " "
            at = start
        }
        return result + all.substring(with: NSRange(location: at, length: NSMaxRange(range) - at))
    }
    var shownBefore: String { shown(NSRange(location: 0, length: selection.location)) }

    static func == (a: PilotField, b: PilotField) -> Bool {
        a.pid == b.pid && a.name == b.name && a.text == b.text && a.selection == b.selection
    }

    /// Whether it's the same field, whatever is in it by now.
    func isSame(as other: PilotField?) -> Bool { other.map { $0.pid == pid && $0.name == name && $0.isArea == isArea && $0.isInPage == isInPage } ?? false }

    // MARK: A list

    /// The mark a list line begins with, such as "\t•\t", and whether anything comes after it.
    static func mark(of line: String) -> (mark: String, isEmpty: Bool)? {
        guard let match = line.firstMatch(of: /^(\s*(?:[•◦▪‣⁃*–-]|\d+[.)]|\[[ x]\])\s+)(.*)$/.ignoresCase()) else { return nil }
        return (String(match.1), match.2.allSatisfy(\.isWhitespace))
    }
}

/// Reads and moves around in the field that has the keyboard. Call it off the main thread: the app
/// has to answer.
enum PilotFields {
    private static let fields: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]

    private static func focused() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        guard let value = PilotAccessibility.copy(system, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// nil when the keyboard isn't in text, in a password, in a search box, or in a browser's own
    /// address bar: nobody talks into those.
    static func now() -> PilotField? {
        wake()
        guard let element = focused(), let role = PilotAccessibility.copy(element, kAXRoleAttribute) as? String else { return nil }
        let subrole = PilotAccessibility.copy(element, kAXSubroleAttribute) as? String
        guard fields.contains(role) || (PilotAccessibility.copy(element, "AXEditableAncestor") != nil), subrole != kAXSecureTextFieldSubrole, subrole != kAXSearchFieldSubrole else { return nil }
        var field = PilotField()
        AXUIElementGetPid(element, &field.pid)
        guard field.pid != getpid() else { return nil }
        let app = NSRunningApplication(processIdentifier: field.pid)
        field.app = app?.localizedName ?? ""
        field.isArea = role == kAXTextAreaRole
        var parent = PilotAccessibility.copy(element, kAXParentAttribute), steps = 0
        while let next = parent, CFGetTypeID(next) == AXUIElementGetTypeID(), steps < 40, !field.isInPage {
            let above = next as! AXUIElement
            field.isInPage = PilotAccessibility.copy(above, kAXRoleAttribute) as? String == "AXWebArea"
            parent = PilotAccessibility.copy(above, kAXParentAttribute)
            steps += 1
        }
        // A browser's field outside the page is its address bar.
        if !field.isInPage, !field.isArea, let id = app?.bundleIdentifier, PilotDefaultApps.isBrowser(id) { return nil }
        field.name = PilotAccessibility.label(of: element, withoutValue: true)
        field.text = PilotAccessibility.copy(element, kAXValueAttribute) as? String ?? ""
        var range = CFRange(location: (field.text as NSString).length, length: 0)
        if let value = PilotAccessibility.copy(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() { AXValueGetValue(value as! AXValue, .cfRange, &range) }
        field.selection = NSRange(location: max(0, range.location), length: max(0, range.length))
        if field.isArea { field.drawnMarks = drawnMarks(of: element, text: field.text, near: field.selection.location) }
        return field
    }

    /// The marks of lists that the app tells about apart from the text. Only around the cursor: a
    /// long document takes long to describe.
    static func drawnMarks(of element: AXUIElement, text: String, near cursor: Int) -> [Int: String] {
        let all = text as NSString, from = max(0, cursor - 6000)
        guard all.length > 0, let styled = styled(element, NSRange(location: from, length: min(all.length, cursor + 6000) - from)) else { return [:] }
        var marks: [Int: String] = [:]
        styled.enumerateAttribute(NSAttributedString.Key("AXListItemPrefix"), in: NSRange(location: 0, length: styled.length)) { value, range, _ in
            guard let name = (value as? NSAttributedString)?.string ?? value as? String else { return }
            let mark = name.first?.isNumber == true ? name : name.contains("incomplete") ? "☐" : name.contains("complete") ? "☑" : name.localizedCaseInsensitiveContains("dash") ? "–" : "•"
            (styled.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: styled.length), options: [.byParagraphs, .substringNotRequired]) { _, line, whole, _ in
                // The app may have the mark in its text as well, and then it isn't only drawn.
                if NSLocationInRange(line.location, range), whole.length > 0, PilotField.mark(of: (styled.string as NSString).substring(with: line)) == nil { marks[from + line.location] = mark }
            }
        }
        // The first line may have begun before what was looked at.
        if from > 0 { marks[from] = nil }
        return marks
    }

    static func styled(_ element: AXUIElement, _ range: NSRange) -> NSAttributedString? {
        var range = CFRange(location: range.location, length: range.length), value: CFTypeRef?
        guard range.length > 0, let wanted = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString, wanted, &value) == .success else { return nil }
        return value as? NSAttributedString
    }

    /// Browsers, and apps made of web pages, only say what's in them once they're asked to.
    private static func wake() {
        guard let app = PilotWindows.frontApp, app.processIdentifier != getpid() else { return }
        PilotAccessibility.wakeAccessibility(AXUIElementCreateApplication(app.processIdentifier), pid: app.processIdentifier, enhanced: PilotDefaultApps.isBrowser(app.bundleIdentifier ?? ""))
    }

    static func current() async -> PilotField? { await Task.detached(priority: .userInitiated) { now() }.value }

    /// Whether the app in front says nothing at all about where the keyboard is. Some browsers don't.
    static func isSilent() async -> Bool { await Task.detached(priority: .userInitiated) { focused() == nil }.value }

    /// Selects part of the text, or puts the cursor there. false when the app doesn't let it.
    ///
    /// Apps made of web pages take the new selection at once but report it a moment later, so asked
    /// straight away they still give the old one. Taken for a refusal, that left words selected that
    /// Pilot thought weren't, and a Backspace meant for the end of the text took them and more with it
    /// (18 December 2026). So it asks again for a little while, and what's selected counts as well as where.
    static func select(_ range: NSRange) -> Bool {
        guard let element = focused() else { return false }
        let expected = (PilotAccessibility.copy(element, kAXValueAttribute) as? String).map { text -> String? in
            let all = text as NSString
            return NSMaxRange(range) <= all.length ? all.substring(with: range) : nil
        } ?? nil
        var wanted = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &wanted), AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success else { return false }
        let deadline = Date().addingTimeInterval(0.3)
        while true {
            guard let now = PilotAccessibility.copy(element, kAXSelectedTextRangeAttribute), CFGetTypeID(now) == AXValueGetTypeID() else { return true }
            var got = CFRange()
            if !AXValueGetValue(now as! AXValue, .cfRange, &got) || (got.location == wanted.location && got.length == wanted.length) { return true }
            if range.length > 0, let expected, let selected = PilotAccessibility.copy(element, kAXSelectedTextAttribute) as? String, same(selected, expected) { return true }
            if Date() >= deadline { return false }
            usleep(25_000)
        }
    }

    /// The same words, whatever the spaces and line breaks around and between them.
    private static func same(_ a: String, _ b: String) -> Bool {
        func bare(_ text: String) -> [Substring] { text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) }
        let x = bare(a)
        return !x.isEmpty && x == bare(b)
    }
}
