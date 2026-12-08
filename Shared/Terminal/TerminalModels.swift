import Foundation

/// A request to the Terminal side of iMCP Helper, which runs the person's own command-line tools.
///
/// The sandboxed app can't run them itself: a program that it starts inherits the sandbox.
/// There is never a shell. A request names one program and its exact arguments.
struct TerminalRequest: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        /// Finds the program and checks that it may run.
        case resolve
        case run
        /// Lists the programs in the folders where people keep their own tools. `program` is ignored.
        case list
    }

    var operation: Operation
    /// A program name, such as `rg`, or a path to it.
    var program: String
    var arguments: [String] = []
    /// The folder that the program starts in, or the home folder.
    var workingDirectory: String?
    var timeoutSeconds: Int = TerminalLimits.defaultTimeout
    /// Whether the program gets iMCP's macOS permissions, such as Full Disk Access.
    /// Otherwise macOS treats it as responsible for its own protected requests.
    var inheritsPermissions: Bool = false
    /// Variables added to the program's fixed environment. Only `requestableEnvironment` is passed on.
    var environment: [String: String]?

    /// The variables that a request may add: git's, which keep a read-only run from reading system config or asking.
    static let requestableEnvironment: Set<String> = [
        "GIT_CONFIG_NOSYSTEM", "GIT_TERMINAL_PROMPT", "GIT_NO_LAZY_FETCH",
    ]
}

struct TerminalResponse: Codable, Equatable, Sendable {
    /// The program's path, for `resolve`.
    var path: String?
    var result: TerminalResult?
    var error: String?
    /// The programs found, for `list`.
    var programs: [TerminalListedProgram]?
}

/// A program that `list` found.
struct TerminalListedProgram: Codable, Equatable, Sendable {
    var name: String
    var path: String
    /// Whether it is a script that starts with `#!`, not a compiled program.
    var isScript: Bool
}

/// How a program ended and what it printed.
struct TerminalResult: Codable, Equatable, Sendable {
    /// The exit status, or 128 plus the signal that ended the program.
    var exitCode: Int32
    var output: String
    var errorOutput: String
    /// Whether `output` or `errorOutput` was cut at its limit.
    var truncated: Bool
    /// Whether iMCP stopped the program because it ran longer than allowed.
    var timedOut: Bool
}

enum TerminalLimits {
    static let defaultTimeout = 60
    static let timeouts = 1 ... 600
    /// The most standard output that goes back to a client, in bytes.
    static let output = 100_000
    /// The most standard error that goes back to a client, in bytes.
    static let errorOutput = 16_000
}

struct TerminalError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    init(_ message: String) { self.message = message }

    var description: String { message }
    var errorDescription: String? { message }
}

/// Programs that iMCP never runs, because their arguments are commands for them to run.
/// Allowing one would turn a tool into a shell.
enum TerminalProgramPolicy {
    static let blockedNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "nu", "pwsh",
        "env", "sudo", "su", "doas",
    ]

    /// Why the program at `path` may not run, or nil when it may.
    static func refusal(forProgramAt path: String) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        guard blockedNames.contains(name) else { return nil }
        return
            "iMCP+ doesn't run \(name), because its arguments are commands for it to run. Add the program or script that you want instead."
    }
}
