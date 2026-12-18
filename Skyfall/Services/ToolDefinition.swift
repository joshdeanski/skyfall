import Foundation

/// A tool the model may call: its name, what it's for, and its JSON schema.
struct ToolDefinition: Sendable, Equatable {
    let name: String
    let description: String
    let parametersJSON: String
}
