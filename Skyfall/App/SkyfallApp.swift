import AppKit
import ServiceManagement
import SwiftUI

/// Skyfall lives in the menu bar. It has no Dock icon, except while its Settings window is open,
/// so it can be switched to like any other app then.
@main
struct SkyfallApp: App {
    @NSApplicationDelegateAdaptor(SkyfallAppDelegate.self) private var delegate

    var body: some Scene {
        // Every window is made by the delegate; this keeps SwiftUI from opening one of its own.
        Settings { EmptyView() }
    }
}

@MainActor
final class SkyfallAppDelegate: NSObject, NSApplicationDelegate {
    private var menuBar: SkyfallMenuBar?
    private let settings = SettingsWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let store = SkyfallStore.shared
        store.showSettings = { [weak self] section in self?.settings.show(section) }
        menuBar = SkyfallMenuBar(store: store, settings: settings)
        PilotController.shared.attach(store: store)
        // The first time, or with no key yet: there's nothing to do before the key is in.
        let environment = ProcessInfo.processInfo
        let underTest = environment.environment["XCTestConfigurationFilePath"] != nil || environment.arguments.contains("-pilotTest") || environment.arguments.contains("-quiet")
        if !store.hasAnthropicKey, PilotController.shared.settings.claudeAccess == .apiKey, !underTest {
            settings.show(.general)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening Skyfall again from Finder or Spotlight while it runs shows its Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show(nil)
        return false
    }
}

/// The Settings window. While it's open Skyfall shows in the Dock and the app switcher.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model = SettingsModel()
    /// The window is always this wide, the sidebar included; only its height can change.
    static let width: CGFloat = 900
    static let minimumSize = NSSize(width: width, height: 600)
    static let defaultSize = NSSize(width: width, height: 700)

    func show(_ section: SettingsSection?) {
        if let section { model.open(section) }
        if window == nil {
            let window = Self.makeWindow(model: model)
            window.delegate = self
            window.center()
            // A new name: frames saved for the old, narrower tabbed window would be too small now.
            window.setFrameAutosaveName("SkyfallSettingsSidebar")
            // A saved frame keeps its height and place, never another width.
            let restored = window.contentRect(forFrameRect: window.frame).size
            if restored.width != Self.width || restored.height < Self.minimumSize.height {
                let top = window.frame.maxY
                window.setContentSize(NSSize(width: Self.width, height: max(restored.height, Self.minimumSize.height)))
                window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
            }
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// The Settings window as it's shown, also drawn by the tests.
    static func makeWindow(model: SettingsModel) -> NSWindow {
        let hosting = NSHostingController(rootView: SkyfallSettingsView(model: model))
        // The view's own smallest and largest sizes: a fixed width, a height of at least 600.
        hosting.sizingOptions = [.minSize, .maxSize]
        // The toolbar (title, back and forward) comes from the SwiftUI view.
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        // No full screen: the green button zooms (+), and its menu keeps Move & Resize.
        window.collectionBehavior.insert(.fullScreenNone)
        window.contentMinSize = minimumSize
        window.contentMaxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        window.setContentSize(defaultSize)
        window.isReleasedWhenClosed = false
        // The title is the section showing, as System Settings does. The view keeps it up to date,
        // but only from its first change: until then the window said "Untitled".
        window.title = model.section.title
        model.onChange = { [weak window] section in window?.title = section.title }
        return window
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // The window's views go too, so nothing they hold stays in memory while it's closed.
        window?.contentViewController = nil
        window = nil
    }
}

/// Which section of Settings shows, and the sections seen before and after it, for the toolbar's
/// back and forward buttons.
@MainActor
@Observable
final class SettingsModel {
    private(set) var section: SettingsSection = .general {
        didSet { onChange?(section) }
    }
    @ObservationIgnored var onChange: ((SettingsSection) -> Void)?
    private var earlier: [SettingsSection] = []
    private var later: [SettingsSection] = []

    var canGoBack: Bool { !earlier.isEmpty }
    var canGoForward: Bool { !later.isEmpty }

    func open(_ next: SettingsSection) {
        guard next != section else { return }
        earlier.append(section)
        later.removeAll()
        section = next
    }

    func goBack() {
        guard let previous = earlier.popLast() else { return }
        later.append(section)
        section = previous
    }

    func goForward() {
        guard let next = later.popLast() else { return }
        earlier.append(section)
        section = next
    }
}

/// Launching at login, through macOS's own list of login items.
@MainActor
enum LaunchAtLogin {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Skyfall: login item: \(error.localizedDescription)")
        }
    }
}
