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

    func show(_ section: SettingsSection?) {
        if let section { model.section = section }
        if window == nil {
            let hosting = NSHostingController(rootView: SkyfallSettingsView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Skyfall Settings"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 640, height: 640))
            window.contentMinSize = NSSize(width: 560, height: 480)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("SkyfallSettings")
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

/// Which tab of Settings shows.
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
