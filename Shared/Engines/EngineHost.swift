import Foundation
import MCP

/// Runs the engines of a manifest and answers `EngineRequest`s for them.
///
/// Each engine's MCP server starts on first use and starts again if it exits.
/// A call that fails because the engine exited isn't repeated,
/// since a lost answer doesn't show that a change failed.
actor EngineHost {
    static let manifestName = "manifest.json"
    /// How long one tool call may take. Transcribing a long recording is the slowest.
    static let callTimeout: Duration = .seconds(600)

    private let directory: URL
    private let home: String
    private var servers: [String: EngineServer] = [:]
    private var starting: [String: Task<EngineServer, Error>] = [:]
    /// For each engine, its own name for each tool name that iMCP offers.
    private var toolNames: [String: [String: String]] = [:]
    private var manifest: EngineManifest?

    init(directory: URL, home: String = NSHomeDirectory()) {
        self.directory = directory
        self.home = home
    }

    /// Answers one request. A failure is a response with `error`.
    func perform(_ request: EngineRequest) async -> EngineResponse {
        do {
            switch request.operation {
            case .list:
                return EngineResponse(tools: try await tools(engine: required(request.engine, "engine")))
            case .call:
                let result = try await call(
                    engine: required(request.engine, "engine"),
                    tool: required(request.tool, "tool"),
                    arguments: request.arguments ?? [:]
                )
                return EngineResponse(result: result)
            case .permissions:
                throw EngineError("Permissions are reported by iMCP Helper, not by an engine.")
            }
        } catch {
            return EngineResponse(error: "\(error)")
        }
    }

    func tools(engine id: String) async throws -> [EngineTool] {
        let spec = try spec(id)
        var tools = try await listedEntries(spec, server: try await server(spec))
            .compactMap { Self.tool(from: $0, prefix: spec.prefix) }
        if let commandLine = spec.commandLine {
            tools.append(Self.tool(for: commandLine))
        }
        return tools
    }

    /// Every page of the engine's tool list, whose names this remembers.
    private func listedEntries(_ spec: EngineSpec, server: EngineServer) async throws -> [Value] {
        var entries: [Value] = []
        var cursor: Value?
        repeat {
            let page = try await server.request(
                "tools/list",
                cursor.map { ["cursor": $0] } ?? [:],
                timeout: .seconds(30)
            )
            entries += page.objectValue?["tools"]?.arrayValue ?? []
            cursor = page.objectValue?["nextCursor"]
        } while cursor?.stringValue != nil
        var names: [String: String] = [:]
        for name in entries.compactMap({ $0.objectValue?["name"]?.stringValue }) {
            names[Self.publicName(name, prefix: spec.prefix)] = name
        }
        toolNames[spec.id] = names
        return entries
    }

    func call(engine id: String, tool name: String, arguments: [String: Value]) async throws -> EngineResult {
        let spec = try spec(id)
        if let commandLine = spec.commandLine, commandLine.name == name {
            return try await run(commandLine, of: spec, arguments: arguments)
        }
        let server = try await server(spec)
        // The engine knows its tools by their own names.
        let engineName = try await engineName(for: name, spec: spec, server: server)
        let reply = try await server.request(
            "tools/call",
            ["name": .string(engineName), "arguments": .object(arguments)],
            timeout: Self.callTimeout
        )
        guard let object = reply.objectValue else { throw EngineError("The engine returned no result.") }
        return EngineResult(
            content: object["content"]?.arrayValue ?? [],
            structuredContent: object["structuredContent"],
            isError: object["isError"]?.boolValue ?? false
        )
    }

    /// Stops every engine.
    func stop() {
        for server in servers.values { server.stop() }
        servers = [:]
    }

    // MARK: - Names and descriptions

    static func publicName(_ engineName: String, prefix: String) -> String {
        engineName.hasPrefix(prefix) ? engineName : prefix + engineName
    }

    static func tool(from entry: Value, prefix: String) -> EngineTool? {
        guard let object = entry.objectValue, let name = object["name"]?.stringValue else { return nil }
        var schema = object["inputSchema"]?.objectValue ?? [:]
        // Strict MCP clients drop the whole tool list over a schema without an object type at its root.
        schema["type"] = "object"
        let annotations = object["annotations"]?.objectValue ?? [:]
        return EngineTool(
            name: publicName(name, prefix: prefix),
            title: object["title"]?.stringValue ?? annotations["title"]?.stringValue,
            description: object["description"]?.stringValue ?? "",
            inputSchema: .object(schema),
            // A missing hint means that the tool changes things, as MCP reads it.
            readOnly: annotations["readOnlyHint"]?.boolValue ?? false,
            destructive: annotations["destructiveHint"]?.boolValue ?? true,
            idempotent: annotations["idempotentHint"]?.boolValue ?? false,
            openWorld: annotations["openWorldHint"]?.boolValue ?? false
        )
    }

    static func tool(for commandLine: EngineCommandLine) -> EngineTool {
        EngineTool(
            name: commandLine.name,
            title: commandLine.name,
            description: commandLine.description,
            inputSchema: [
                "type": "object",
                "properties": [
                    "args": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "The command and its arguments, one per item. No shell reads them.",
                    ],
                    "confirm": [
                        "type": "boolean",
                        "description": "Set to true only after the person agreed to this exact command.",
                    ],
                ],
                "required": ["args"],
                "additionalProperties": false,
            ],
            readOnly: false,
            destructive: true,
            idempotent: false,
            openWorld: false
        )
    }

    private func engineName(for publicName: String, spec: EngineSpec, server: EngineServer) async throws
        -> String
    {
        if let name = toolNames[spec.id]?[publicName] { return name }
        _ = try await listedEntries(spec, server: server)
        if let name = toolNames[spec.id]?[publicName] { return name }
        throw EngineError("Unknown tool: \(publicName)")
    }

    // MARK: - Command line

    private func run(_ commandLine: EngineCommandLine, of spec: EngineSpec, arguments: [String: Value])
        async throws -> EngineResult
    {
        guard let items = arguments["args"]?.arrayValue else { throw EngineError("args is required.") }
        let args = try items.map { item -> String in
            guard let text = item.stringValue, !text.contains("\0") else {
                throw EngineError("Every item of args must be a string.")
            }
            return text
        }
        guard let command = args.first, !command.hasPrefix("-") else {
            throw EngineError("args must start with a command name.")
        }
        guard !commandLine.deniedCommands.contains(command) else {
            throw EngineError("\(commandLine.name) doesn't run `\(command)`, which sets up or serves this Mac.")
        }
        prepareFiles(spec)
        let child = try EngineChild(
            executable: expand(spec.executable),
            arguments: commandLine.arguments.map(expand) + args,
            environment: environment(spec)
        )
        // Nothing is typed into the command, so it can't wait at a prompt.
        Darwin.close(child.input)
        let outcome: (Int32, Data, Data) = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let group = DispatchGroup()
                let collected = CollectedOutput()
                group.enter()
                Thread.detachNewThread {
                    EngineChild.drain(child.error) { collected.appendError($0) }
                    group.leave()
                }
                let watchdog = DispatchWorkItem { child.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: watchdog)
                EngineChild.drain(child.output) { collected.appendOutput($0) }
                group.wait()
                let code = child.wait()
                watchdog.cancel()
                continuation.resume(returning: (code, collected.output, collected.error))
            }
        }
        let (code, output, errorOutput) = outcome
        var text = String(decoding: output, as: UTF8.self)
        if code != 0 {
            text += "\nExit status \(code). " + String(decoding: errorOutput.suffix(8000), as: UTF8.self)
        }
        return EngineResult(
            content: [["type": "text", "text": .string(text)]],
            structuredContent: nil,
            isError: code != 0
        )
    }

    // MARK: - Processes

    private func loadManifest() throws -> EngineManifest {
        if let manifest { return manifest }
        let url = directory.appendingPathComponent(Self.manifestName)
        guard let data = try? Data(contentsOf: url) else {
            throw EngineError("This build of iMCP Helper doesn't include any engines.")
        }
        let loaded = try JSONDecoder().decode(EngineManifest.self, from: data)
        manifest = loaded
        return loaded
    }

    private func spec(_ id: String) throws -> EngineSpec {
        guard let spec = try loadManifest().engines.first(where: { $0.id == id }) else {
            throw EngineError("This build of iMCP Helper doesn't include the \(id) engine.")
        }
        return spec
    }

    private func server(_ spec: EngineSpec) async throws -> EngineServer {
        if let server = servers[spec.id], server.isRunning { return server }
        if let task = starting[spec.id] { return try await task.value }
        prepareFiles(spec)
        let executable = expand(spec.executable)
        let arguments = spec.arguments.map(expand)
        let environment = environment(spec)
        let task = Task {
            let server = EngineServer(
                child: try EngineChild(executable: executable, arguments: arguments, environment: environment)
            )
            do { try await server.initialize() } catch {
                server.stop()
                throw error
            }
            return server
        }
        starting[spec.id] = task
        defer { starting[spec.id] = nil }
        let server = try await task.value
        servers[spec.id] = server
        return server
    }

    private func expand(_ text: String) -> String {
        text.replacingOccurrences(of: "${ENGINES}", with: directory.path)
            .replacingOccurrences(of: "${HOME}", with: home)
    }

    /// A fixed environment, so that nothing from the login session changes what an engine runs.
    private func environment(_ spec: EngineSpec) -> [String: String] {
        var environment = [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        for (key, value) in spec.environment { environment[key] = expand(value) }
        return environment
    }

    private func prepareFiles(_ spec: EngineSpec) {
        for file in spec.files ?? [] {
            let url = URL(fileURLWithPath: expand(file.path))
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? Data(expand(file.contents).utf8).write(to: url, options: .atomic)
        }
    }

    private func required(_ value: String?, _ name: String) throws -> String {
        guard let value else { throw EngineError("The request has no \(name).") }
        return value
    }
}

/// The output of a command, collected from two reading threads.
private final class CollectedOutput: @unchecked Sendable {
    private static let limit = 4 * 1024 * 1024
    private let lock = NSLock()
    private var outputData = Data()
    private var errorData = Data()

    func appendOutput(_ data: Data) {
        lock.withLock { if outputData.count < Self.limit { outputData.append(data) } }
    }

    func appendError(_ data: Data) {
        lock.withLock { if errorData.count < Self.limit { errorData.append(data) } }
    }

    var output: Data { lock.withLock { outputData } }
    var error: Data { lock.withLock { errorData } }
}
