import Foundation
import MCP

/// The engines that a build of iMCP Helper carries, described by `Engines/manifest.json`.
///
/// An engine is an MCP server that speaks over standard input and output,
/// bundled inside iMCP Helper so that it runs with the helper's permissions.
/// `Scripts/assemble-engines.sh` writes the manifest from local sources,
/// so the repository names no engine file and holds no engine code.
struct EngineManifest: Codable, Equatable, Sendable {
    var engines: [EngineSpec]
}

struct EngineSpec: Codable, Equatable, Sendable {
    /// `notes` or `reminders`: the iMCP service that offers the engine's tools.
    var id: String
    /// Added to each tool name that doesn't start with it already.
    var prefix: String
    /// The program to run. `${ENGINES}` stands for the engines directory.
    var executable: String
    /// Arguments that start the MCP server.
    var arguments: [String]
    var environment: [String: String]
    /// Files that the engine expects, written when they're missing. `${HOME}` stands for the home folder.
    var files: [EngineFile]?
    /// A tool that runs the engine's command line, for commands that its MCP server leaves out.
    var commandLine: EngineCommandLine?
}

struct EngineFile: Codable, Equatable, Sendable {
    var path: String
    var contents: String
}

struct EngineCommandLine: Codable, Equatable, Sendable {
    var name: String
    var description: String
    /// Arguments that come before the caller's.
    var arguments: [String]
    /// The only commands that run. List the ones that no other tool covers and that read no files,
    /// so that the command line can't get around what the engine's own tools restrict.
    var allowedCommands: [String]
}

/// A tool as an engine describes it.
struct EngineTool: Codable, Equatable, Sendable {
    var name: String
    var title: String?
    var description: String
    var inputSchema: Value
    var readOnly: Bool
    var destructive: Bool
    var idempotent: Bool
    var openWorld: Bool
}

/// What an engine's tool returned.
struct EngineResult: Codable, Equatable, Sendable {
    /// The MCP content blocks.
    var content: [Value]
    var structuredContent: Value?
    var isError: Bool
}

/// The state of one macOS permission of iMCP Helper.
struct HelperPermission: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case granted
        case denied
        case notDetermined
        /// macOS asks the first time the helper uses it, and reports nothing before.
        case askedOnUse
    }

    var id: String
    var name: String
    var state: State
    var detail: String?
}

/// A request to the engine side of iMCP Helper.
struct EngineRequest: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        case list
        case call
        case permissions
    }

    var operation: Operation
    var engine: String?
    var tool: String?
    var arguments: [String: Value]?
}

struct EngineResponse: Codable, Equatable, Sendable {
    var tools: [EngineTool]?
    var result: EngineResult?
    var permissions: [HelperPermission]?
    var error: String?
}

struct EngineError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    init(_ message: String) { self.message = message }

    var description: String { message }
    var errorDescription: String? { message }
}
