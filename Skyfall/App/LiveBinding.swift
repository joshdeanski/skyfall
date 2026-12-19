import SwiftUI

/// Bindings SwiftUI may read away from the main thread.
///
/// On macOS 26 SwiftUI can read a binding while it renders in the background. A `get` closure written
/// inside a view belongs to the main actor, and Swift 6 stops the app when it runs anywhere else: Settings
/// crashed that way (19 December 2026). These read through a key path instead, which isn't checked. Setting
/// only ever happens from a click or a key, on the main thread.
nonisolated enum Live {
    /// Reads and writes `path` on `root`.
    static func binding<Root: AnyObject & Sendable, Value>(_ root: Root, _ path: ReferenceWritableKeyPath<Root, Value>) -> Binding<Value> {
        Binding(get: { root[keyPath: path] }, set: { root[keyPath: path] = $0 })
    }

    /// Reads `path` on `root`, and leaves setting to `set`.
    static func binding<Root: AnyObject & Sendable, Value>(_ root: Root, _ path: KeyPath<Root, Value>, set: @escaping (Value) -> Void) -> Binding<Value> {
        Binding(get: { root[keyPath: path] }, set: set)
    }
}
