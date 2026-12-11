import Foundation

/// A retired engine tool that iMCP's own tools replaced, with the native replacements to name in its refusal.
struct EngineRetirement: Codable, Equatable, Sendable {
    var tool: String
    var replacement: [String]

    /// The refusal returned to a client that still calls the retired engine tool name.
    var refusal: String {
        let names = replacement.joined(separator: " and ")
        return "\(tool) was retired. Use \(names) instead."
    }
}

/// An engine tool that iMCP's own tools replaced.
struct EngineCoverage: Codable, Equatable, Sendable {
    var tool: String
    var by: [String]
}

struct EngineError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var description: String { message }
    var errorDescription: String? { message }
}
