import Foundation

/// Where Skyfall keeps its files (not secrets: those are in the Keychain).
struct StorageLayout: Sendable {
    let rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else if let override = ProcessInfo.processInfo.environment["SKYFALL_DATA_DIR"], !override.isEmpty {
            self.rootURL = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            self.rootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Skyfall", isDirectory: true)
        }
    }
}
