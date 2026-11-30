import Foundation
import JSONSchema
import MCP

/// One command-line tool that the person added.
struct TerminalToolDefinition: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// What clients call the tool, after `terminal_`.
    var name = ""
    /// What the tool does and when to use it, for clients.
    var summary = ""
    /// The command line, in the syntax of `TerminalCommand`.
    var command = ""
    /// Where the program was when the tool was saved. Only this file runs,
    /// so that a program added later under the same name doesn't take its place.
    var programPath = ""
    /// What each placeholder and switch means, for clients.
    var parameterDescriptions: [String: String] = [:]
    var isReadOnly = false
    /// Whether the person approves each run. Tools that only read never ask.
    var confirmsEachRun = true
    /// Whether the program gets iMCP's macOS permissions, such as Full Disk Access.
    var inheritsPermissions = false
    var workingDirectory = ""
    var timeoutSeconds = TerminalLimits.defaultTimeout

    static let namePrefix = "terminal_"
    /// MCP clients commonly refuse tool names longer than 64 characters.
    static let nameLimit = 64 - namePrefix.count

    var toolName: String { Self.namePrefix + name }

    /// A name made of the characters that every client accepts.
    static func sanitizedName(_ text: String) -> String {
        let mapped = text.lowercased().map { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-") ? character : "_"
        }
        return String(String(mapped).prefix(nameLimit))
    }

    /// Whether clients are told that the tool only reads,
    /// which a tool that lets them pass their own options can't be.
    func isEffectivelyReadOnly(_ command: TerminalCommand) -> Bool {
        isReadOnly && !command.acceptsOptions
    }

    /// The parsed command, after checking everything that a tool needs. Throws what to fix.
    func validate(against others: [TerminalToolDefinition]) throws -> TerminalCommand {
        guard !name.isEmpty, name == Self.sanitizedName(name) else {
            throw TerminalError("Give the tool a name of lowercase letters, digits, - and _.")
        }
        guard !others.contains(where: { $0.id != id && $0.name == name }) else {
            throw TerminalError("Another tool is named \(name).")
        }
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TerminalError("Describe what the tool does, so that AI apps know when to use it.")
        }
        let folder = workingDirectory
        guard folder.isEmpty || folder.hasPrefix("/") || folder.hasPrefix("~/") || folder == "~" else {
            throw TerminalError("The folder must be a full path.")
        }
        return try TerminalCommand(command)
    }
}

/// The person's Terminal tools, kept in iMCP's settings.
final class TerminalToolStore: @unchecked Sendable {
    static let shared = TerminalToolStore(defaults: .standard)
    static let defaultsKey = "terminalTools"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: (data: Data?, definitions: [TerminalToolDefinition])?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var definitions: [TerminalToolDefinition] {
        lock.withLock { load() }
    }

    /// Adds the tool, or replaces the one with the same ID, after validating it.
    func save(_ definition: TerminalToolDefinition) throws {
        try lock.withLock {
            var all = load()
            _ = try definition.validate(against: all)
            if let index = all.firstIndex(where: { $0.id == definition.id }) {
                all[index] = definition
            } else {
                all.append(definition)
            }
            defaults.set(try JSONEncoder().encode(all), forKey: Self.defaultsKey)
        }
    }

    func remove(_ id: UUID) {
        lock.withLock {
            let remaining = load().filter { $0.id != id }
            guard let data = try? JSONEncoder().encode(remaining) else { return }
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Call only with `lock` held.
    private func load() -> [TerminalToolDefinition] {
        let data = defaults.data(forKey: Self.defaultsKey)
        if let cache, cache.data == data { return cache.definitions }
        let definitions = data.flatMap { try? JSONDecoder().decode([TerminalToolDefinition].self, from: $0) } ?? []
        cache = (data, definitions)
        return definitions
    }
}

/// The person's own command-line tools, offered to clients as MCP tools.
///
/// The programs run in iMCP Helper, since the sandboxed app can't run them.
/// "Allow tools that make changes" and the per-tool switches apply as to any other tool,
/// and a tool that changes things also asks before each run unless the person turned that off.
final class TerminalService: Service {
    typealias Transport = @Sendable (TerminalRequest) async throws -> TerminalResponse

    static let shared = TerminalService(
        store: .shared,
        transport: { try await HomeService.shared.terminal($0) },
        confirmer: MacOutboundConfirmer(),
        home: TerminalService.accountHome
    )

    let store: TerminalToolStore
    private let transport: Transport
    private let confirmer: any OutboundConfirming
    private let home: String

    init(
        store: TerminalToolStore,
        transport: @escaping Transport,
        confirmer: any OutboundConfirming,
        home: String
    ) {
        self.store = store
        self.transport = transport
        self.confirmer = confirmer
        self.home = home
    }

    /// The account's home folder, which in the sandbox isn't `NSHomeDirectory()`.
    static var accountHome: String {
        getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    }

    var writesEnabledByDefault: Bool { false }

    var tools: [Tool] {
        // An explicit return keeps the protocol's result builder off this getter.
        return store.definitions.compactMap { definition in
            // A saved tool that no longer parses stays in Settings to be fixed, and isn't offered.
            guard let command = try? TerminalCommand(definition.command) else { return nil }
            return tool(for: definition, command: command)
        }
    }

    /// The path that iMCP Helper would run for a program, or why it won't.
    func resolve(_ program: String) async throws -> String {
        let response = try await transport(TerminalRequest(operation: .resolve, program: program))
        if let message = response.error { throw TerminalError(message) }
        guard let path = response.path else { throw TerminalError("iMCP Helper found no program.") }
        return path
    }

    private func tool(for definition: TerminalToolDefinition, command: TerminalCommand) -> Tool {
        let schema = command.inputSchema(descriptions: definition.parameterDescriptions)
        let readOnly = definition.isEffectivelyReadOnly(command)
        let asks = !readOnly && definition.confirmsEachRun
        var description = definition.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        description +=
            "\n\nRuns \(command.program) on the user's Mac. No shell reads the arguments, so wildcards, pipes, and ~ in them aren't expanded."
        if asks {
            description +=
                " The user approves each run on the Mac, within \(OutboundConfirmation.timeout.components.seconds) seconds."
        }
        return Tool(
            name: definition.toolName,
            description: description,
            inputSchema: EngineCatalog.schema(from: schema),
            rawInputSchema: schema,
            annotations: .init(
                title: definition.name,
                readOnlyHint: readOnly,
                destructiveHint: !readOnly,
                idempotentHint: readOnly,
                openWorldHint: true
            )
        ) { [self] values in
            try await run(definition, command: command, values: values, asks: asks)
        }
    }

    private func run(
        _ definition: TerminalToolDefinition,
        command: TerminalCommand,
        values: [String: Value],
        asks: Bool
    ) async throws -> Value {
        let arguments = try command.arguments(for: values, home: home)
        let folder = definition.workingDirectory
        var request = TerminalRequest(
            operation: .run,
            program: try await resolve(definition.programPath.isEmpty ? command.program : definition.programPath),
            arguments: arguments,
            workingDirectory: folder == "~" || folder.hasPrefix("~/") ? home + folder.dropFirst() : folder,
            timeoutSeconds: definition.timeoutSeconds,
            inheritsPermissions: definition.inheritsPermissions
        )
        if request.workingDirectory?.isEmpty == true { request.workingDirectory = nil }

        let send = { [transport, request] in try await transport(request) }
        let response: TerminalResponse
        if asks {
            response = try await confirmer.approve(
                Self.confirmation(for: definition, request: request, clientName: ToolCallContext.clientName),
                then: send
            )
        } else {
            response = try await send()
        }
        if let message = response.error { throw TerminalError(message) }
        guard let result = response.result else { throw TerminalError("iMCP Helper returned no result.") }
        return try Self.value(from: result, timeoutSeconds: request.timeoutSeconds)
    }

    // MARK: - Approval

    static func confirmation(
        for definition: TerminalToolDefinition,
        request: TerminalRequest,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        var details: [OutboundConfirmationRequest.Detail] = [
            .init(label: "Tool", value: definition.toolName, isIdentifier: true),
            .init(label: "Program", value: request.program, isIdentifier: true),
        ]
        if let folder = request.workingDirectory {
            details.append(.init(label: "Folder", value: folder, isIdentifier: true))
        }
        if request.inheritsPermissions {
            details.append(.init(label: "Access", value: "iMCP's permissions, including Full Disk Access"))
        }
        // Quotes show where each argument starts and ends, so that spaces can't fake another line.
        let arguments = request.arguments.enumerated()
            .map { "\($0.offset + 1). \"\(visible($0.element))\"" }
            .joined(separator: "\n")
        return OutboundConfirmationRequest(
            action: "Run Command",
            clientName: clientName,
            details: details,
            body: arguments.isEmpty ? "No arguments." : arguments
        )
    }

    /// An argument with every character that could hide or reorder text written as its code,
    /// and its quotes and backslashes escaped, so that the person approves what will run.
    static func visible(_ argument: String) -> String {
        argument.unicodeScalars.reduce(into: "") { text, scalar in
            let properties = scalar.properties
            let code = "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            if scalar == "\"" || scalar == "\\" {
                text += "\\"
                text.unicodeScalars.append(scalar)
            } else if properties.isDefaultIgnorableCodePoint {
                text += code
            } else {
                switch properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                    text += code
                default:
                    text.unicodeScalars.append(scalar)
                }
            }
        }
    }

    // MARK: - Results

    static func value(from result: TerminalResult, timeoutSeconds: Int) throws -> Value {
        if result.timedOut || result.exitCode != 0 {
            var message =
                result.timedOut
                ? "The command ran longer than \(timeoutSeconds) seconds and was stopped. A change may have completed."
                : "The command ended with exit status \(result.exitCode)."
            if !result.errorOutput.isEmpty { message += "\n\nStandard error:\n\(result.errorOutput)" }
            if !result.output.isEmpty { message += "\n\nOutput:\n\(result.output)" }
            if result.truncated { message += "\n\n(Output was cut at iMCP's limit.)" }
            throw TerminalError(message)
        }
        var value: [String: Value] = ["output": .string(result.output)]
        if !result.errorOutput.isEmpty { value["errorOutput"] = .string(result.errorOutput) }
        if result.truncated { value["truncated"] = true }
        return .object(value)
    }
}
