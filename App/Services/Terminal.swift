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
    /// For a tool that takes any arguments: command lines of the same program that only read.
    /// A run whose arguments one of them could have made runs without asking.
    var readOnlyCommands: [String] = []
    var isReadOnly = false
    /// Whether the program gets iMCP's macOS permissions, such as Full Disk Access.
    var inheritsPermissions = false
    var workingDirectory = ""
    var timeoutSeconds = TerminalLimits.defaultTimeout

    static let namePrefix = "terminal_"
    /// Names of the Terminal service's own tools, which a saved tool can't take.
    static let reservedNames: Set<String> = ["discover", "add_tool"]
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
        guard !Self.reservedNames.contains(name) else {
            throw TerminalError("\(name) is the name of a built-in Terminal tool. Choose another.")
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
        let parsed = try TerminalCommand(command)
        _ = try readOnlyForms(for: parsed)
        return parsed
    }

    /// The parsed `readOnlyCommands`. Throws what to fix.
    ///
    /// Only the arguments of a form matter: the tool always runs its own program.
    func readOnlyForms(for command: TerminalCommand) throws -> [TerminalCommand] {
        guard !readOnlyCommands.isEmpty else { return [] }
        guard command.acceptsOptions else {
            throw TerminalError("Commands that run without asking are only for a tool that takes any arguments.")
        }
        let program = (command.program as NSString).lastPathComponent
        return try readOnlyCommands.map { line in
            let form: TerminalCommand
            do { form = try TerminalCommand(line) } catch {
                throw TerminalError("\(line): \(error.localizedDescription)")
            }
            guard (form.program as NSString).lastPathComponent == program else {
                throw TerminalError("\(line) doesn't run \(program).")
            }
            guard !form.acceptsOptions else {
                throw TerminalError("\(line) lets the AI app add its own options, so it can't run without asking.")
            }
            return form
        }
    }

    /// The commands that run while "Allow tools that make changes" is off, without asking:
    /// the saved ones and the catalog's read-only commands for the same program.
    /// Only for a tool that takes any arguments.
    func allReadOnlyCommands(for command: TerminalCommand) -> [String] {
        guard command.acceptsOptions else { return [] }
        let program = (command.program as NSString).lastPathComponent
        let catalog =
            TerminalCatalog.entries.first { ($0.program as NSString).lastPathComponent == program }?
            .readOnlyCommands ?? []
        var seen = Set<String>()
        return (readOnlyCommands + catalog).filter { seen.insert($0).inserted }
    }

    /// Whether a run with these arguments only reads: a read-only command could have made exactly these arguments.
    func isReadOnlyRun(_ arguments: [String], command: TerminalCommand, home: String) -> Bool {
        var all = self
        all.readOnlyCommands = allReadOnlyCommands(for: command)
        guard let forms = try? all.readOnlyForms(for: command) else { return false }
        return forms.contains { $0.produces(arguments, home: home) }
    }
}

extension TerminalToolDefinition {
    private enum CodingKeys: String, CodingKey {
        case id, name, summary, command, programPath, parameterDescriptions, readOnlyCommands, isReadOnly
        case inheritsPermissions, workingDirectory, timeoutSeconds
    }

    /// Reads tools saved by any earlier version, which may lack newer fields.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = TerminalToolDefinition()
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? defaults.summary
        command = try container.decodeIfPresent(String.self, forKey: .command) ?? defaults.command
        programPath = try container.decodeIfPresent(String.self, forKey: .programPath) ?? defaults.programPath
        parameterDescriptions =
            try container.decodeIfPresent([String: String].self, forKey: .parameterDescriptions) ?? [:]
        readOnlyCommands = try container.decodeIfPresent([String].self, forKey: .readOnlyCommands) ?? []
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        inheritsPermissions =
            try container.decodeIfPresent(Bool.self, forKey: .inheritsPermissions) ?? defaults.inheritsPermissions
        workingDirectory =
            try container.decodeIfPresent(String.self, forKey: .workingDirectory) ?? defaults.workingDirectory
        timeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? defaults.timeoutSeconds
    }

    /// The program that the tool runs, for telling tools of one program apart.
    var programKey: String? {
        if !programPath.isEmpty { return programPath }
        return (try? TerminalCommand(command))?.program
    }
}

/// The person's Terminal tools, kept in iMCP's settings.
final class TerminalToolStore: @unchecked Sendable {
    static let shared = TerminalToolStore(defaults: .standard)
    static let defaultsKey = "terminalTools"

    let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: (data: Data?, definitions: [TerminalToolDefinition])?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var definitions: [TerminalToolDefinition] {
        lock.withLock { load() }
    }

    /// Adds the tool, or replaces the one with the same ID, after validating it.
    /// A new tool for a program that already has one is refused, so that each program is listed once.
    func save(_ definition: TerminalToolDefinition) throws {
        try lock.withLock {
            var all = load()
            _ = try definition.validate(against: all)
            if let index = all.firstIndex(where: { $0.id == definition.id }) {
                all[index] = definition
            } else {
                if let program = definition.programKey, let existing = all.first(where: { $0.programKey == program }) {
                    throw TerminalError(
                        "\(existing.toolName) already runs \(program). Change that tool instead, so that the program is listed once."
                    )
                }
                all.append(definition)
            }
            defaults.set(try JSONEncoder().encode(all), forKey: Self.defaultsKey)
        }
    }

    static let consolidatedKey = "terminalToolsConsolidated"

    /// Once per Mac, folds tools that run the same program into the one that takes any arguments.
    /// Returns the names of the tools that were folded in.
    @discardableResult
    func consolidateOnce() -> [String] {
        lock.withLock {
            guard !defaults.bool(forKey: Self.consolidatedKey) else { return [] }
            let (kept, removed) = Self.consolidated(load())
            if !removed.isEmpty {
                guard let data = try? JSONEncoder().encode(kept) else { return [] }
                defaults.set(data, forKey: Self.defaultsKey)
            }
            defaults.set(true, forKey: Self.consolidatedKey)
            return removed.map(\.toolName)
        }
    }

    /// Tools of one program, folded into the one that takes any arguments. That tool can already run
    /// whatever the others ran, after asking. It keeps its own name, switch, and permissions,
    /// takes the longest time limit, and runs without asking the forms that only read:
    /// those of folded tools marked read-only, and the catalog's for the program.
    /// A program with no such tool keeps all its tools, since folding them would widen what may run.
    static func consolidated(
        _ definitions: [TerminalToolDefinition]
    ) -> (kept: [TerminalToolDefinition], removed: [TerminalToolDefinition]) {
        var kept = definitions
        var removed: [TerminalToolDefinition] = []
        let groups = Dictionary(grouping: definitions.indices) { definitions[$0].programKey ?? "" }
        for (program, indices) in groups where !program.isEmpty && indices.count > 1 {
            guard
                let generalIndex = indices.first(where: {
                    (try? TerminalCommand(definitions[$0].command))?.acceptsOptions == true
                }),
                let general = try? TerminalCommand(definitions[generalIndex].command)
            else { continue }
            var merged = definitions[generalIndex]
            var forms = merged.readOnlyCommands
            let name = (program as NSString).lastPathComponent
            if let entry = TerminalCatalog.entries.first(where: { ($0.program as NSString).lastPathComponent == name })
            {
                forms += entry.readOnlyCommands
            }
            for index in indices where index != generalIndex {
                let other = definitions[index]
                if other.isReadOnly, let command = try? TerminalCommand(other.command), !command.acceptsOptions {
                    forms.append(other.command)
                }
                merged.timeoutSeconds = max(merged.timeoutSeconds, other.timeoutSeconds)
                removed.append(other)
            }
            var seen = Set<String>()
            merged.readOnlyCommands = forms.filter { seen.insert($0).inserted }
            // A form that doesn't fit the program is dropped rather than keeping the duplicates.
            merged.readOnlyCommands = merged.readOnlyCommands.filter { line in
                var single = merged
                single.readOnlyCommands = [line]
                return (try? single.readOnlyForms(for: general)) != nil
            }
            kept[generalIndex] = merged
        }
        let removedIDs = Set(removed.map(\.id))
        return (kept.filter { !removedIDs.contains($0.id) }, removed)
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
/// Each tool follows Terminal's "Allow tools that make changes" and the per-tool switches like any other tool:
/// its read-only commands always run, without asking. Anything else needs that setting,
/// and the person approves each run (or Approve automatically does, if it is on).
final class TerminalService: Service {
    typealias Transport = @Sendable (TerminalRequest) async throws -> TerminalResponse

    static let shared = TerminalService(
        store: .shared,
        transport: { try await HomeService.shared.terminal($0) },
        confirmer: MacOutboundConfirmer(),
        home: TerminalService.accountHome
    )

    let store: TerminalToolStore
    let transport: Transport
    let discoveryCache: TerminalDiscoveryCache
    private let confirmer: any OutboundConfirming
    private let home: String
    /// Called after a tool was added by a client, so that Settings and clients list the tools again.
    nonisolated(unsafe) var onToolsChanged: (@Sendable () -> Void)?

    init(
        store: TerminalToolStore,
        transport: @escaping Transport,
        confirmer: any OutboundConfirming,
        home: String
    ) {
        self.store = store
        self.transport = transport
        discoveryCache = TerminalDiscoveryCache(defaults: store.defaults)
        self.confirmer = confirmer
        self.home = home
        store.consolidateOnce()
    }

    /// The account's home folder, which in the sandbox isn't `NSHomeDirectory()`.
    static var accountHome: String {
        getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    }

    var writesEnabledByDefault: Bool { false }

    var tools: [Tool] {
        // An explicit return keeps the protocol's result builder off this getter.
        let writes = areWritesEnabled(defaults: store.defaults)
        let saved: [Tool] = store.definitions.compactMap { definition in
            // A saved tool that no longer parses stays in Settings to be fixed, and isn't offered.
            guard let command = try? TerminalCommand(definition.command) else { return nil }
            return tool(for: definition, command: command, writesEnabled: writes)
        }
        return [discoverTool, addTool] + saved
    }

    // MARK: - Finding and adding tools

    private var discoverTool: Tool {
        Tool(
            name: "terminal_discover",
            description:
                "Finds command-line tools on this Mac. found lists common ones, such as ffmpeg and rg, with their common uses; other_tools lists the rest from Homebrew, /usr/local/bin and ~/.local/bin. Each program becomes one tool that takes any arguments: its read-only commands always run, and anything else needs Terminal's \"Allow tools that make changes\" and the user's approval. Shows what is already added. Set refresh to scan again instead of using the last scan.",
            inputSchema: .object(
                properties: [
                    "refresh": .boolean(description: "Scan the Mac again. Off by default, which uses the last scan.")
                ],
                additionalProperties: false
            ),
            annotations: .init(title: "Find Terminal Tools", readOnlyHint: true, openWorldHint: false)
        ) { [self] values in
            let refresh = try TerminalAddRequest.flag("refresh", in: values) ?? false
            let (scan, cached) = try await discover(refresh: refresh)
            return Self.discoverResult(scan: scan, cached: cached, added: store.definitions)
        }
    }

    private var addTool: Tool {
        Tool(
            name: "terminal_add_tool",
            description:
                "Adds one Terminal tool for a program, which then takes any arguments. Give catalog_name from terminal_discover, or program (a name, such as tokei, or a full path). The user approves it on the Mac. Each program gets one tool, so a program that already has one is refused.",
            inputSchema: .object(
                properties: [
                    "catalog_name": .string(
                        description: "The catalog_name of a program that terminal_discover listed."
                    ),
                    "program": .string(
                        description: "Any other program: its name, looked for in the usual folders, or a full path."
                    ),
                    "use_imcp_permissions": .boolean(
                        description:
                            "Give the program iMCP's macOS permissions, such as Full Disk Access. Off by default."
                    ),
                    "working_folder": .string(description: "A full path, or one starting with ~/."),
                    "timeout_seconds": .integer(
                        description: "How long a run may take, from 1 to 600. The default is 60.",
                        minimum: TerminalLimits.timeouts.lowerBound,
                        maximum: TerminalLimits.timeouts.upperBound
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Add Terminal Tool",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { [self] values in
            try await addTool(TerminalAddRequest(values), clientName: ToolCallContext.clientName)
        }
    }

    /// The tool for a program at `path`: the catalog's, when the catalog knows the program.
    static func definition(forProgramAt path: String) -> TerminalToolDefinition {
        let name = (path as NSString).lastPathComponent
        if let entry = TerminalCatalog.entries.first(where: { ($0.program as NSString).lastPathComponent == name }) {
            return entry.definition(programPath: path)
        }
        return TerminalToolDefinition(
            name: TerminalToolDefinition.sanitizedName(name),
            summary: "Runs \(name) with the arguments that you give, one per item in args.",
            command: "\(TerminalCommand.quoted(path)) {args...}",
            programPath: path,
            parameterDescriptions: ["args": "The arguments for \(name), one per item, as you would type them after it."]
        )
    }

    /// Builds the tool, asks the person, and saves it. Nothing is saved without approval.
    func addTool(_ request: TerminalAddRequest, clientName: String?) async throws -> Value {
        var definition: TerminalToolDefinition
        if let catalogName = request.catalogName {
            // A command's name from before one tool per program still finds its program.
            guard
                let entry = TerminalCatalog.entries.first(where: {
                    $0.toolName == catalogName || $0.templates.contains { $0.name == catalogName }
                })
            else {
                throw TerminalError(
                    "There is no catalog program named \(catalogName). Call terminal_discover for the names."
                )
            }
            var found = try await discover().scan.suggestions.first { $0.id == entry.id }
            if found == nil { found = try await discover(refresh: true).scan.suggestions.first { $0.id == entry.id } }
            guard let found else { throw TerminalError("\(entry.title) isn't installed on this Mac.") }
            definition = entry.definition(programPath: found.path)
        } else {
            // `TerminalAddRequest` has checked that one of the two is given.
            definition = Self.definition(forProgramAt: try await resolve(request.program ?? ""))
        }
        if let existing = store.definitions.first(where: { $0.programKey == definition.programPath }) {
            throw TerminalError("\(existing.toolName) already runs \(definition.programPath).")
        }
        if let value = request.inheritsPermissions { definition.inheritsPermissions = value }
        if let value = request.workingDirectory { definition.workingDirectory = value }
        if let value = request.timeoutSeconds { definition.timeoutSeconds = value }

        let command = try definition.validate(against: store.definitions)
        let confirmation = Self.addConfirmation(for: definition, command: command, clientName: clientName)
        return try await confirmer.approve(confirmation) {
            try store.save(definition)
            onToolsChanged?()
            return [
                "added": .string(definition.toolName),
                "program": .string(definition.programPath),
                "read_only_commands": .array(definition.allReadOnlyCommands(for: command).map { .string($0) }),
            ]
        }
    }

    static func addConfirmation(
        for definition: TerminalToolDefinition,
        command: TerminalCommand,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let forms = definition.allReadOnlyCommands(for: command)
        var details: [OutboundConfirmationRequest.Detail] = [
            .init(label: "Tool", value: definition.toolName, isIdentifier: true),
            .init(label: "Program", value: definition.programPath, isIdentifier: true),
            .init(
                label: "Runs",
                value: definition.isEffectivelyReadOnly(command)
                    ? "Without asking, because it only reads"
                    : "Any arguments, when \"Allow tools that make changes\" is on and you approve each run"
            ),
        ]
        if !forms.isEmpty {
            details.append(.init(label: "Always runs", value: forms.joined(separator: "\n"), isIdentifier: true))
        }
        if definition.inheritsPermissions {
            details.append(.init(label: "Access", value: "iMCP's permissions, including Full Disk Access"))
        }
        if !definition.workingDirectory.isEmpty {
            details.append(.init(label: "Folder", value: definition.workingDirectory, isIdentifier: true))
        }
        details.append(.init(label: "Time limit", value: "\(definition.timeoutSeconds) seconds"))
        return OutboundConfirmationRequest(
            action: "Add Terminal Tool",
            clientName: clientName,
            details: details,
            body: definition.summary
        )
    }

    /// The path that iMCP Helper would run for a program, or why it won't.
    func resolve(_ program: String) async throws -> String {
        let response = try await transport(TerminalRequest(operation: .resolve, program: program))
        if let message = response.error { throw TerminalError(message) }
        guard let path = response.path else { throw TerminalError("iMCP Helper found no program.") }
        return path
    }

    /// A tool that takes any arguments is offered while "Allow tools that make changes" is off
    /// only for its read-only commands, and then it counts as a tool that only reads.
    private func tool(
        for definition: TerminalToolDefinition,
        command: TerminalCommand,
        writesEnabled: Bool
    ) -> Tool {
        let schema = command.inputSchema(descriptions: definition.parameterDescriptions)
        let readOnly = definition.isEffectivelyReadOnly(command)
        let forms = definition.allReadOnlyCommands(for: command)
        let readsOnly = !readOnly && !writesEnabled && !forms.isEmpty
        var description = definition.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        description +=
            "\n\nRuns \(command.program) on the user's Mac. No shell reads the arguments, so wildcards, pipes, and ~ in them aren't expanded."
        if !readOnly {
            if !forms.isEmpty {
                description +=
                    " These commands only read and always run: "
                    + forms.map { TerminalCatalogEntry.usage(of: $0) }.joined(separator: "; ") + "."
            }
            description +=
                writesEnabled
                ? " Any other arguments need the user's approval on the Mac, within \(OutboundConfirmation.timeout.components.seconds) seconds."
                : " \"Allow tools that make changes\" is off in Terminal's settings, so only those commands run now."
        }
        return Tool(
            name: definition.toolName,
            description: description,
            inputSchema: EngineCatalog.schema(from: schema),
            rawInputSchema: schema,
            annotations: .init(
                title: definition.name,
                readOnlyHint: readOnly || readsOnly,
                destructiveHint: !(readOnly || readsOnly),
                idempotentHint: readOnly || readsOnly,
                openWorldHint: true
            )
        ) { [self] values in
            try await run(definition, command: command, values: values, readOnly: readOnly)
        }
    }

    private func run(
        _ definition: TerminalToolDefinition,
        command: TerminalCommand,
        values: [String: Value],
        readOnly: Bool
    ) async throws -> Value {
        let arguments = try command.arguments(for: values, home: home)
        let reads = readOnly || definition.isReadOnlyRun(arguments, command: command, home: home)
        // Checked again here: the tool may have been listed while the setting was on.
        if !reads, !areWritesEnabled(defaults: store.defaults) {
            throw WritesDisabledError(tool: definition.toolName)
        }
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
        if reads {
            response = try await send()
        } else {
            response = try await confirmer.approve(
                Self.confirmation(for: definition, request: request, clientName: ToolCallContext.clientName),
                then: send
            )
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

/// What a client asked `terminal_add_tool` for, checked for type and completeness.
struct TerminalAddRequest: Equatable, Sendable {
    var catalogName: String?
    var program: String?
    var inheritsPermissions: Bool?
    var workingDirectory: String?
    var timeoutSeconds: Int?

    init(_ values: [String: Value]) throws {
        catalogName = try Self.text("catalog_name", in: values)
        program = try Self.text("program", in: values)
        inheritsPermissions = try Self.flag("use_imcp_permissions", in: values)
        workingDirectory = try Self.text("working_folder", in: values)
        if let value = values["timeout_seconds"], !value.isNull {
            guard let seconds = value.intValue, TerminalLimits.timeouts.contains(seconds) else {
                throw TerminalError(
                    "timeout_seconds must be a whole number from \(TerminalLimits.timeouts.lowerBound) to \(TerminalLimits.timeouts.upperBound)."
                )
            }
            timeoutSeconds = seconds
        }
        switch (catalogName, program) {
        case (nil, nil): throw TerminalError("Give catalog_name or program.")
        case (.some, .some): throw TerminalError("Give catalog_name or program, not both.")
        case (nil, .some(let program)) where program.trimmingCharacters(in: .whitespaces).isEmpty:
            throw TerminalError("program can't be empty.")
        default: break
        }
    }

    /// A boolean argument, or nil when it is left out.
    static func flag(_ key: String, in values: [String: Value]) throws -> Bool? {
        guard let value = values[key], !value.isNull else { return nil }
        guard let flag = value.boolValue else { throw TerminalError("\(key) must be true or false.") }
        return flag
    }

    /// A text argument, or nil when it is left out.
    static func text(_ key: String, in values: [String: Value]) throws -> String? {
        guard let value = values[key], !value.isNull else { return nil }
        guard let text = value.stringValue else { throw TerminalError("\(key) must be text.") }
        return text
    }
}
