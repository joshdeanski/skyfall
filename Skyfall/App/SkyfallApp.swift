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
        if !store.hasAnthropicKey, !underTest {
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
    static let minimumSize = NSSize(width: 780, height: 600)
    static let defaultSize = NSSize(width: 860, height: 660)

    func show(_ section: SettingsSection?) {
        if let section { model.section = section }
        if window == nil {
            let hosting = NSHostingController(rootView: SkyfallSettingsView(model: model))
            // The window's smallest size comes from the sidebar layout; its size otherwise is the window's own.
            hosting.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Skyfall Settings"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.contentMinSize = Self.minimumSize
            window.setContentSize(Self.defaultSize)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            // A new name: frames saved for the old, narrower tabbed window would be too small now.
            window.setFrameAutosaveName("SkyfallSettingsSidebar")
            let restored = window.contentRect(forFrameRect: window.frame).size
            if restored.width < Self.minimumSize.width || restored.height < Self.minimumSize.height {
                window.setContentSize(Self.defaultSize)
                window.center()
            }
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // The window's views go too, so nothing they hold stays in memory while it's closed.
        window?.contentViewController = nil
        window = nil
    }
}

/// Which section of Settings shows.
@MainActor
@Observable
final class SettingsModel {
    var section: SettingsSection = .general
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
