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
    static let listTimeout: Duration = .seconds(30)
    /// The newer MCP revision, which some engines need on a request before they serve their skills.
    private static let modernMeta: Value = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": EngineServer.clientCapabilities,
    ]

    private let directory: URL
    private let home: String
    /// Running servers, keyed by engine, or by engine and variant.
    private var servers: [String: EngineServer] = [:]
    private var starting: [String: Task<EngineServer, Error>] = [:]
    /// For each engine, its own name for each tool name that iMCP offers.
    private var toolNames: [String: [String: String]] = [:]
    /// For each engine, its own names of the tools that say they only read.
    private var readingTools: [String: Set<String>] = [:]
    private var surfaces: [String: EngineSurface] = [:]
    private var manifest: EngineManifest?
    /// Checks that the engines are the ones that were signed, before any manifest is read or engine runs.
    /// It throws to refuse every request. Nil runs them unchecked, as the tests do.
    private let integrity: (@Sendable () async throws -> Void)?

    init(
        directory: URL,
        home: String = NSHomeDirectory(),
        integrity: (@Sendable () async throws -> Void)? = nil
    ) {
        self.directory = directory
        self.home = home
        self.integrity = integrity
    }

    /// Answers one request. A failure is a response with `error`.
    func perform(_ request: EngineRequest) async -> EngineResponse {
        do {
            if let integrity { try await integrity() }
            let params = request.params ?? [:]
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
            case .surface:
                return EngineResponse(surface: try await surface(engine: required(request.engine, "engine")))
            case .getPrompt:
                let engine = try required(request.engine, "engine")
                return EngineResponse(reply: try await prompt(engine: engine, params: params))
            case .readResource:
                let engine = try required(request.engine, "engine")
                return EngineResponse(reply: try await resource(engine: engine, params: params))
            case .complete:
                let engine = try required(request.engine, "engine")
                return EngineResponse(reply: try await completion(engine: engine, params: params))
            }
        } catch {
            return EngineResponse(error: "\(error)")
        }
    }

    /// Stops every engine.
    func stop() {
        for server in servers.values { server.stop() }
        servers = [:]
        surfaces = [:]
    }

    // MARK: - Tools

    func tools(engine id: String) async throws -> [EngineTool] {
        let spec = try spec(id)
        let retired = Set((spec.retired ?? []).map(\.tool))
        let main = try await listedEntries(spec, server: try await server(spec))
            .compactMap { Self.tool(from: $0, spec: spec) }
            .filter { !retired.contains($0.name) }
        var added: [EngineTool] = []
        if let line = spec.readOnlyCommandLine, line.commands?.isEmpty == false {
            added.append(Self.tool(for: line, readOnly: true))
        }
        if let line = spec.commandLine {
            added.append(Self.tool(for: line))
        }
        for variant in spec.variants ?? [] {
            // A variant that doesn't start takes only its own tools with it.
            guard
                let server = try? await server(spec, variant: variant),
                let entries = try? await pages("tools/list", of: "tools", from: server)
            else { continue }
            added += variant.tools.compactMap { declared in
                entries.first { $0.objectValue?["name"]?.stringValue == declared.name }
                    .flatMap { Self.tool(from: $0, spec: spec, variant: declared) }
            }
        }
        let taken = Set(added.map(\.name))
        return main.filter { !taken.contains($0.name) } + added
    }

    /// Every page of a list that the engine answers in pages.
    private func pages(_ method: String, of key: String, from server: EngineServer) async throws -> [Value] {
        var entries: [Value] = []
        var cursor: Value?
        repeat {
            let page = try await server.request(
                method,
                cursor.map { ["cursor": $0] } ?? [:],
                timeout: Self.listTimeout
            )
            entries += page.objectValue?[key]?.arrayValue ?? []
            cursor = page.objectValue?["nextCursor"]
        } while cursor?.stringValue != nil
        return entries
    }

    /// The engine's tool list, whose names this remembers.
    private func listedEntries(_ spec: EngineSpec, server: EngineServer) async throws -> [Value] {
        let entries = try await pages("tools/list", of: "tools", from: server)
        var names: [String: String] = [:]
        var reading = Set<String>()
        for entry in entries {
            guard let object = entry.objectValue, let name = object["name"]?.stringValue else { continue }
            names[spec.publicName(name)] = name
            if object["annotations"]?.objectValue?["readOnlyHint"]?.boolValue == true { reading.insert(name) }
        }
        toolNames[spec.id] = names
        readingTools[spec.id] = reading
        return entries
    }

    func call(engine id: String, tool name: String, arguments: [String: Value]) async throws -> EngineResult {
        let spec = try spec(id)
        if let gone = spec.retired?.first(where: { $0.tool == name }) { throw EngineError(gone.refusal) }
        let arguments = try relayed(arguments, through: name, of: spec)
        if let line = spec.readOnlyCommandLine, line.name == name {
            guard line.commands?.isEmpty == false else { throw EngineError("Unknown tool: \(name)") }
            return try await run(line, of: spec, arguments: arguments)
        }
        if let line = spec.commandLine, line.name == name {
            return try await run(line, of: spec, arguments: arguments)
        }
        for variant in spec.variants ?? [] {
            guard
                let declared = variant.tools.first(where: {
                    ($0.publicName ?? spec.publicName($0.name)) == name
                })
            else { continue }
            let checked = try check(arguments, with: declared.guardRules, of: spec)
            let reply = try await send(
                tool: declared.name,
                arguments: checked,
                to: try await server(spec, variant: variant)
            )
            // A variant's widgets belong to tools that iMCP doesn't offer, so their links are dropped.
            return try Self.result(from: reply, meta: nil)
        }
        let server = try await server(spec)
        // The engine knows its tools by their own names.
        let engineName = try await engineName(for: name, spec: spec, server: server)
        let checked = try check(arguments, with: spec.guards?.first { $0.tool == engineName }, of: spec)
        let reply = try await send(tool: engineName, arguments: checked, to: server)
        // A widget calls tools by the names in the result, so they must be the names that iMCP offers.
        // A hint that names the tool just called stays as it is when that tool changes things,
        // so that a widget can't run it again.
        let own = Dictionary(
            (toolNames[spec.id] ?? [:]).map { ($0.value, $0.key) },
            uniquingKeysWith: { first, _ in first }
        )
        let meta = Self.meta(of: reply).map {
            Self.renamingTools(
                in: $0,
                names: own,
                keeping: readingTools[spec.id]?.contains(engineName) == true ? nil : engineName
            )
        }
        return try Self.result(from: reply, meta: meta)
    }

    private func send(tool: String, arguments: [String: Value], to server: EngineServer) async throws -> Value {
        try await server.request(
            "tools/call",
            ["name": .string(tool), "arguments": .object(arguments)],
            timeout: Self.callTimeout
        )
    }

    private func check(_ arguments: [String: Value], with rules: EngineToolGuard?, of spec: EngineSpec) throws
        -> [String: Value]
    {
        guard let rules else { return arguments }
        return try rules.check(arguments, readRoots: (spec.readRoots ?? []).map(expand), home: home)
    }

    /// A relaying tool's arguments, with the change's own arguments under the same limits as the tools
    /// that it equals, since the engine runs the change without iMCP seeing a call to them.
    private func relayed(_ arguments: [String: Value], through name: String, of spec: EngineSpec) throws
        -> [String: Value]
    {
        guard let relay = spec.relays?.first(where: { $0.tool == name }) else { return arguments }
        let change = try relay.change(in: arguments)
        var payload = change.payload
        for target in change.targets {
            payload = try check(payload, with: spec.limits(on: target), of: spec)
        }
        var checked = arguments
        checked[relay.payload] = .object(payload)
        return checked
    }

    // MARK: - Prompts, resources, and completions

    func surface(engine id: String) async throws -> EngineSurface {
        let spec = try spec(id)
        let server = try await server(spec)
        if toolNames[spec.id] == nil { _ = try await listedEntries(spec, server: server) }
        let offered = server.capabilities
        let rules = spec.offers
        // Skills and prompts name the engine's tools by the engine's own names.
        let note = Self.namingNote(for: spec, offered: toolNames[spec.id] ?? [:])
        var surface = EngineSurface()
        if offered["prompts"] != nil {
            surface.prompts = try await pages("prompts/list", of: "prompts", from: server).compactMap { entry in
                guard let name = entry.objectValue?["name"]?.stringValue else { return nil }
                return EngineOffer(
                    key: name,
                    entry: Self.adding(note, to: entry),
                    tools: rules?.prompts?[name] ?? []
                )
            }
        }
        if offered["resources"] != nil {
            let mainRules = (rules?.resources ?? []).filter { $0.variant == nil }
            surface.resources = try await pages("resources/list", of: "resources", from: server)
                .compactMap { entry in
                    guard let uri = entry.objectValue?["uri"]?.stringValue else { return nil }
                    // Widgets and skills are the engine's own files. Anything else may hold the person's data.
                    if uri.hasPrefix("ui://") || uri.hasPrefix("skill://") {
                        return EngineOffer(key: uri, entry: entry, tools: [])
                    }
                    guard let rule = mainRules.first(where: { EngineSurface.matches(uri, rule: $0) }) else {
                        return nil
                    }
                    return EngineOffer(key: uri, entry: entry, tools: [rule.tool])
                }
            // An engine may have no templates, and some answer that with an error.
            let templates =
                (try? await pages("resources/templates/list", of: "resourceTemplates", from: server)) ?? []
            surface.templates = templates.compactMap { entry in
                guard let template = entry.objectValue?["uriTemplate"]?.stringValue,
                    let rule = mainRules.first(where: { template.hasPrefix($0.uri) })
                else { return nil }
                return EngineOffer(key: template, entry: entry, tools: [rule.tool])
            }
            for skill in await skills(from: server)
            where !surface.resources.contains(where: { $0.key == skill.key }) {
                surface.resources.append(
                    EngineOffer(key: skill.key, entry: Self.adding(note, to: skill.entry), tools: [])
                )
            }
        }
        surface.readRules = rules?.resources ?? []
        for rule in surface.readRules {
            guard let template = rule.template, !surface.templates.contains(where: { $0.key == template }) else {
                continue
            }
            surface.templates.append(
                EngineOffer(
                    key: template,
                    entry: ["uriTemplate": .string(template), "name": .string(rule.name ?? template)],
                    tools: [rule.tool]
                )
            )
        }
        if offered["completions"] != nil { surface.completions = rules?.completions ?? [:] }
        surface.covered = spec.covered ?? []
        surface.retired = spec.retired ?? []
        surfaces[spec.id] = surface
        return surface
    }

    /// The engine's skills as resources. An engine without the Skills extension answers with an error.
    private func skills(from server: EngineServer) async -> [EngineOffer] {
        guard
            let reply = try? await server.request(
                "skills/list",
                ["_meta": Self.modernMeta],
                timeout: Self.listTimeout
            ),
            let skills = reply.objectValue?["skills"]?.arrayValue
        else { return [] }
        return skills.compactMap { skill in
            guard let object = skill.objectValue, let uri = object["uri"]?.stringValue,
                uri.hasPrefix("skill://")
            else { return nil }
            let frontmatter = object["frontmatter"]?.objectValue ?? [:]
            var entry: [String: Value] = [
                "uri": .string(uri),
                "name": .string(frontmatter["name"]?.stringValue ?? uri),
                "mimeType": "text/markdown",
            ]
            if let description = frontmatter["description"] { entry["description"] = description }
            return EngineOffer(key: uri, entry: .object(entry), tools: [])
        }
    }

    private func knownSurface(_ id: String) async throws -> EngineSurface {
        if let surface = surfaces[id] { return surface }
        return try await surface(engine: id)
    }

    func prompt(engine id: String, params: [String: Value]) async throws -> Value {
        let surface = try await knownSurface(id)
        guard let name = params["name"]?.stringValue, surface.prompts.contains(where: { $0.key == name })
        else { throw EngineError("Unknown prompt.") }
        let reply = try await server(try spec(id)).request(
            "prompts/get",
            ["name": .string(name), "arguments": params["arguments"] ?? .object([:])],
            timeout: Self.listTimeout
        )
        return Self.withoutTransportFields(reply)
    }

    func resource(engine id: String, params: [String: Value]) async throws -> Value {
        let spec = try spec(id)
        let surface = try await knownSurface(id)
        guard let uri = params["uri"]?.stringValue, surface.requirement(forResource: uri) != nil else {
            throw EngineError("Unknown resource.")
        }
        var variant: EngineVariant?
        if !surface.resources.contains(where: { $0.key == uri }),
            let name = surface.readRules.first(where: { EngineSurface.matches(uri, rule: $0) })?.variant
        {
            guard let found = spec.variants?.first(where: { $0.id == name }) else {
                throw EngineError("Unknown resource.")
            }
            variant = found
        }
        var request: [String: Value] = ["uri": .string(uri)]
        if uri.hasPrefix("skill://") { request["_meta"] = Self.modernMeta }
        let reply = try await server(spec, variant: variant)
            .request("resources/read", request, timeout: Self.callTimeout)
        return Self.withoutTransportFields(reply)
    }

    func completion(engine id: String, params: [String: Value]) async throws -> Value {
        let surface = try await knownSurface(id)
        let reference = params["ref"]?.objectValue ?? [:]
        let argument = params["argument"]?.objectValue ?? [:]
        let isPrompt = surface.prompts.contains { $0.key == reference["name"]?.stringValue }
        let isResource = (surface.templates + surface.resources).contains {
            $0.key == reference["uri"]?.stringValue
        }
        guard isPrompt || isResource, let name = argument["name"]?.stringValue,
            surface.completions[name] != nil
        else { throw EngineError("There is nothing to complete.") }
        let reply = try await server(try spec(id)).request(
            "completion/complete",
            ["ref": .object(reference), "argument": .object(argument)],
            timeout: Self.listTimeout
        )
        return Self.withoutTransportFields(reply)
    }

    // MARK: - Names and descriptions

    static func publicName(_ engineName: String, prefix: String) -> String {
        engineName.hasPrefix(prefix) ? engineName : prefix + engineName
    }

    /// What to tell a client beside the engine's prompts and skills when iMCP offers its tools under other names,
    /// or `nil` when the names are the engine's own. `offered` maps the names that iMCP offers to the engine's.
    static func namingNote(for spec: EngineSpec, offered: [String: String]) -> String? {
        guard offered.contains(where: { $0.key != $0.value }) else { return nil }
        let exceptions = offered.filter { $0.key != publicName($0.value, prefix: spec.prefix) }
            .map { "\($0.value) is \($0.key)" }
            .sorted()
        guard !exceptions.isEmpty else { return "In iMCP+, the names of these tools start with \(spec.prefix)." }
        return "In iMCP+, the names of these tools start with \(spec.prefix), except that "
            + exceptions.joined(separator: ", ") + "."
    }

    static func tool(from entry: Value, spec: EngineSpec, variant: EngineVariantTool? = nil) -> EngineTool? {
        guard let object = entry.objectValue, let name = object["name"]?.stringValue else { return nil }
        var schema = object["inputSchema"]?.objectValue ?? [:]
        // Strict MCP clients drop the whole tool list over a schema without an object type at its root.
        schema["type"] = "object"
        let annotations = object["annotations"]?.objectValue ?? [:]
        let enforced = variant?.readOnly == true
        // A missing hint means that the tool changes things, as MCP reads it.
        let readOnly = enforced || (annotations["readOnlyHint"]?.boolValue ?? false)
        let destructive = !enforced && (annotations["destructiveHint"]?.boolValue ?? true)
        return EngineTool(
            name: variant?.publicName ?? spec.publicName(name),
            title: variant?.title ?? object["title"]?.stringValue ?? annotations["title"]?.stringValue,
            description: variant?.description ?? object["description"]?.stringValue ?? "",
            inputSchema: .object(schema),
            readOnly: readOnly,
            destructive: destructive,
            idempotent: enforced || (annotations["idempotentHint"]?.boolValue ?? false),
            openWorld: annotations["openWorldHint"]?.boolValue ?? false,
            meta: variant == nil ? object["_meta"]?.objectValue : nil
        )
    }

    static func tool(for commandLine: EngineCommandLine, readOnly: Bool = false) -> EngineTool {
        EngineTool(
            name: commandLine.name,
            title: commandLine.title ?? commandLine.name,
            description: commandLine.description,
            inputSchema: [
                "type": "object",
                "properties": [
                    "args": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "The command and its arguments, one per item. No shell reads them.",
                    ]
                ],
                "required": ["args"],
                "additionalProperties": false,
            ],
            readOnly: readOnly,
            destructive: !readOnly,
            idempotent: readOnly,
            openWorld: commandLine.openWorld ?? false
        )
    }

    /// A reply's `_meta`, without what the engine says about itself.
    static func meta(of reply: Value) -> Value? {
        guard var meta = reply.objectValue?["_meta"]?.objectValue else { return nil }
        meta["io.modelcontextprotocol/serverInfo"] = nil
        return meta.isEmpty ? nil : .object(meta)
    }

    private static func result(from reply: Value, meta: Value?) throws -> EngineResult {
        guard let object = reply.objectValue else { throw EngineError("The engine returned no result.") }
        return EngineResult(
            content: object["content"]?.arrayValue ?? [],
            structuredContent: object["structuredContent"],
            isError: object["isError"]?.boolValue ?? false,
            meta: meta?.objectValue
        )
    }

    /// Replaces the engine's own tool name in every `toolName`, except `keeping`.
    static func renamingTools(in value: Value, names: [String: String], keeping: String?) -> Value {
        switch value {
        case .object(var object):
            for (key, item) in object {
                if key == "toolName", let name = item.stringValue, name != keeping, let offered = names[name] {
                    object[key] = .string(offered)
                } else {
                    object[key] = renamingTools(in: item, names: names, keeping: keeping)
                }
            }
            return .object(object)
        case .array(let items):
            return .array(items.map { renamingTools(in: $0, names: names, keeping: keeping) })
        default:
            return value
        }
    }

    private static func adding(_ note: String?, to entry: Value) -> Value {
        guard let note, var object = entry.objectValue else { return entry }
        let description = object["description"]?.stringValue
        object["description"] = .string(description.map { "\($0) \(note)" } ?? note)
        return .object(object)
    }

    /// A reply without the fields that belong to the engine's own connection.
    private static func withoutTransportFields(_ reply: Value) -> Value {
        guard var object = reply.objectValue else { return reply }
        for key in ["resultType", "ttlMs", "cacheScope"] { object[key] = nil }
        object["_meta"] = meta(of: reply)
        return .object(object)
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
        var args = try items.map { item -> String in
            guard let text = item.stringValue, !text.contains("\0") else {
                throw EngineError("Every item of args must be a string.")
            }
            return text
        }
        if let rules = commandLine.commands {
            args = try EngineArgumentCheck(
                rules: rules,
                readRoots: (spec.readRoots ?? []).map(expand),
                home: home
            ).check(args).arguments
        } else {
            let commands = commandLine.allowedCommands ?? []
            guard let command = args.first, commands.contains(command) else {
                let allowed = commands.joined(separator: ", ")
                throw EngineError("args must start with one of these commands: \(allowed).")
            }
        }
        prepareFiles(spec.files)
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
            throw EngineError("This build of iMCP+ Helper doesn't include any engines.")
        }
        let loaded = try JSONDecoder().decode(EngineManifest.self, from: data)
        manifest = loaded
        return loaded
    }

    private func spec(_ id: String) throws -> EngineSpec {
        guard let spec = try loadManifest().engines.first(where: { $0.id == id }) else {
            throw EngineError("This build of iMCP+ Helper doesn't include the \(id) engine.")
        }
        return spec
    }

    private func server(_ spec: EngineSpec, variant: EngineVariant? = nil) async throws -> EngineServer {
        let key = variant.map { "\(spec.id)/\($0.id)" } ?? spec.id
        if let server = servers[key], server.isRunning { return server }
        if let task = starting[key] { return try await task.value }
        // A new process may offer something else.
        if variant == nil { surfaces[spec.id] = nil }
        prepareFiles((spec.files ?? []) + (variant?.files ?? []))
        let executable = expand(spec.executable)
        let arguments = spec.arguments.map(expand)
        let environment = environment(spec, variant: variant)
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
        starting[key] = task
        defer { starting[key] = nil }
        let server = try await task.value
        servers[key] = server
        return server
    }

    private func expand(_ text: String) -> String {
        text.replacingOccurrences(of: "${ENGINES}", with: directory.path)
            .replacingOccurrences(of: "${HOME}", with: home)
    }

    /// A fixed environment, so that nothing from the login session changes what an engine runs.
    private func environment(_ spec: EngineSpec, variant: EngineVariant? = nil) -> [String: String] {
        var environment = [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        let added = spec.environment.merging(variant?.environment ?? [:]) { $1 }
        for (key, value) in added { environment[key] = expand(value) }
        return environment
    }

    private func prepareFiles(_ files: [EngineFile]?) {
        for file in files ?? [] {
            let url = URL(fileURLWithPath: expand(file.path))
            let wanted = Data(expand(file.contents).utf8)
            // Verify-or-rewrite: these files live outside the bundle seal, so a file that already
            // exists with different contents is restored to what the description names, not trusted.
            if let current = try? Data(contentsOf: url), current == wanted { continue }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? wanted.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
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
