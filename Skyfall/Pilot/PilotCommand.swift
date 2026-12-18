import CoreGraphics
import Foundation

/// Where a pointer command points.
enum PilotTarget: Equatable, Sendable {
    case point(CGPoint)
    case element(Int)
}

enum PilotMouseButton: String, Equatable, Sendable {
    case left
    case right
}

enum PilotScrollDirection: String, Equatable, Sendable, CaseIterable {
    case up, down, left, right
}

/// Visual drawn on the overlay.
enum PilotShape: Equatable, Sendable {
    case box(CGRect)
    case circle(center: CGPoint, radius: CGFloat)
    case arrow(from: CGPoint, to: CGPoint)
    case label(at: CGPoint)
    case highlight(element: Int)
}

struct PilotBubbleStyle: Equatable, Sendable {
    var background: String?
    var foreground: String?
    var fontSize: Double?
}

enum PilotCommand: Equatable, Sendable {
    case move(PilotTarget)
    case click(PilotTarget?, button: PilotMouseButton, count: Int)
    /// Press at `from`, move through `via` (a freehand path), release at `to`.
    case drag(from: PilotTarget, to: PilotTarget, via: [PilotTarget] = [])
    case scroll(PilotScrollDirection, amount: Int, at: PilotTarget?)
    case type(String, into: PilotTarget?)
    /// Puts text on the clipboard and pastes it (⌘V): fast and reliable for long text and tables.
    case paste(String, into: PilotTarget?)
    case key(String)
    case open(String)
    /// A site in a browser window of its own, instead of a tab.
    case openWindow(String)
    /// Go to a web address, in the current tab or a new one.
    case openURL(String, newTab: Bool = false)
    /// Waits a set time on purpose, whatever the screen does, without ending the job. `afterStill`: first
    /// until the screen has stopped changing, such as an animation finishing.
    case hold(seconds: Double, afterStill: Bool)
    /// Lets the user watch and read: until the screen stops moving, then for as long as reading what's
    /// new on it takes. The time is worked out from the words, never picked.
    case watch
    /// Something drawn over the screen to show or explain a thing.
    case mark(PilotAnnotation)
    /// Takes drawings off the screen by number; all of them when there are none.
    case erase([Int])
    /// Choose something in the front app's menus, such as ["Edit", "Copy"].
    case menu([String])
    /// Move and size a window of an app, in the screenshot's pixels.
    case place(app: String, window: String?, area: CGRect)
    case wait(milliseconds: Int)
    case say(String)
    case note(String)
    /// Writes down something read on screen so it's still known after navigating away.
    case remember(String)
    case draw(PilotShape, label: String?)
    case clear
    case style(PilotBubbleStyle)
    case confirm(String)
    case look
    case ask(String)
    case done(String?)

    /// Commands that move the mouse or keyboard.
    var isInput: Bool {
        switch self {
        case .move, .click, .drag, .scroll, .type, .paste, .key: true
        default: false
        }
    }

    /// Commands that send keystrokes to the front app.
    var isKeyboard: Bool {
        switch self {
        case .type, .paste, .key: true
        default: false
        }
    }

    /// Commands that end the model's batch.
    var endsBatch: Bool {
        switch self {
        case .look, .ask, .done: true
        default: false
        }
    }

    /// Short text for the activity log and timing traces.
    var summary: String {
        switch self {
        case .move(let target): "move \(target.summary)"
        case .click(let target, let button, let count):
            (count == 3 ? "triple-click" : count == 2 ? "double-click" : button == .right ? "right-click" : "click") + (target.map { " \($0.summary)" } ?? "")
        case .drag(let from, let to, let via):
            via.isEmpty ? "drag \(from.summary) → \(to.summary)" : "drag \(from.summary) → \(to.summary) through \(via.count) points"
        case .scroll(let direction, let amount, _): "scroll \(direction.rawValue) \(amount)"
        case .type(let text, let into):
            "type \(text.count) chars" + (into.map { " into \($0.summary)" } ?? "")
        case .paste(let text, let into):
            "paste \(text.count) chars" + (into.map { " into \($0.summary)" } ?? "")
        case .key(let combo): "key \(combo)"
        case .open(let app): "open \(app)"
        case .openWindow(let address): "open in a new window \(address)"
        case .hold(let seconds, let afterStill): (afterStill ? "wait until still, then " : "wait ") + String(format: "%g s", seconds)
        case .watch: "let them read"
        case .mark(let mark): "draw \(mark.kind.rawValue)" + (mark.what.map { " around “\($0)”" } ?? "") + (mark.text.map { " “\($0.prefix(30))”" } ?? "")
        case .erase(let numbers): numbers.isEmpty ? "erase all drawings" : "erase " + numbers.map { "#\($0)" }.joined(separator: ", ")
        case .openURL(let url, let newTab): (newTab ? "open in a new tab " : "open ") + url
        case .menu(let path): "menu \(path.joined(separator: " > "))"
        case .place(let app, let window, let area): "place \(app)\(window.map { " “\($0)”" } ?? "") in \(PilotArranger.corners(area))"
        case .wait(let ms): "wait \(ms)ms"
        case .say(let text): "say \(text.prefix(40))"
        case .note(let text): "note \(text.prefix(40))"
        case .remember(let text): "remember \(text.prefix(40))"
        case .draw(let shape, _): "draw \(shape)"
        case .clear: "clear"
        case .style: "style"
        case .confirm(let text): "confirm \(text.prefix(40))"
        case .look: "look"
        case .ask(let text): "ask \(text.prefix(40))"
        case .done: "done"
        }
    }
}

extension PilotTarget {
    var summary: String {
        switch self {
        case .point(let p): "\(Int(p.x)),\(Int(p.y))"
        case .element(let id): "@\(id)"
        }
    }
}
