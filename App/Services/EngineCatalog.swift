import Foundation
import JSONSchema
import MCP

/// The engines' tools, as iMCP offers them under the Notes and Reminders services.
///
/// The engines run inside iMCP Helper, so the app learns their tools from the helper
/// and keeps the answer, which lets it list them as soon as it starts.
/// A build without engines offers nothing from here.
/// "Allow tools that make changes" and the per-tool switches apply to these tools as to any other.
final class EngineCatalog: @unchecked Sendable {
    typealias Transport = @Sendable (EngineRequest) async throws -> EngineResponse

    static let shared = EngineCatalog(
        bundled: bundledEngines(in: Bundle.main.bundleURL),
        defaults: .standard
    )

    static let notesEngine = "notes"
    static let remindersEngine = "reminders"

    private let bundled: Set<String>
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: [String: [EngineTool]] = [:]
    /// The tools made from `cache`, since iMCP reads a service's tools several times for each call.
    private var built: [String: [Tool]] = [:]
    private var transport: Transport?

    init(bundled: Set<String>, defaults: UserDefaults, transport: Transport? = nil) {
        self.bundled = bundled
        self.defaults = defaults
        self.transport = transport
        for engine in bundled {
            if let data = defaults.data(forKey: Self.cacheKey(engine)),
                let tools = try? JSONDecoder().decode([EngineTool].self, from: data)
            {
                cache[engine] = tools
            }
        }
    }

    /// The engines that the helper inside the app at `bundleURL` carries.
    static func bundledEngines(in bundleURL: URL) -> Set<String> {
        let manifest = bundleURL.appendingPathComponent(
            "Contents/Helpers/iMCP Helper.app/Contents/Resources/Engines/manifest.json"
        )
        guard let data = try? Data(contentsOf: manifest),
            let decoded = try? JSONDecoder().decode(EngineManifest.self, from: data)
        else { return [] }
        return Set(decoded.engines.map(\.id))
    }

    /// Sets how requests reach the helper.
    func connect(_ transport: @escaping Transport) {
        lock.withLock { self.transport = transport }
    }

    func isBundled(_ engine: String) -> Bool { bundled.contains(engine) }

    /// The engine's tools that iMCP knows about.
    func tools(for engine: String) -> [Tool] {
        lock.withLock {
            if let tools = built[engine] { return tools }
            let tools = (cache[engine] ?? []).map { tool(for: $0, engine: engine) }
            built[engine] = tools
            return tools
        }
    }

    /// Asks the helper for the engine's tools. Returns whether they changed.
    @discardableResult
    func refresh(_ engine: String) async throws -> Bool {
        guard bundled.contains(engine) else { return false }
        let response = try await send(EngineRequest(operation: .list, engine: engine))
        guard let tools = response.tools else { throw EngineError("iMCP Helper listed no tools.") }
        let changed = lock.withLock {
            guard cache[engine] != tools else { return false }
            cache[engine] = tools
            built[engine] = nil
            return true
        }
        if changed, let data = try? JSONEncoder().encode(tools) {
            defaults.set(data, forKey: Self.cacheKey(engine))
        }
        return changed
    }

    private static func cacheKey(_ engine: String) -> String { "engineTools.\(engine)" }

    private func send(_ request: EngineRequest) async throws -> EngineResponse {
        guard let transport = lock.withLock({ transport }) else {
            throw EngineError("iMCP isn't connected to iMCP Helper yet.")
        }
        let response = try await transport(request)
        if let message = response.error { throw EngineError(message) }
        return response
    }

    private func tool(for description: EngineTool, engine: String) -> Tool {
        let name = description.name
        // The helper validates nothing here: the engine checks its own arguments.
        let schema = Self.schema(from: description.inputSchema)
        return Tool(
            name: name,
            description: description.description,
            inputSchema: schema,
            rawInputSchema: description.inputSchema,
            annotations: .init(
                title: description.title,
                readOnlyHint: description.readOnly,
                destructiveHint: description.destructive,
                idempotentHint: description.idempotent,
                openWorldHint: description.openWorld
            )
        ) { [weak self] arguments in
            guard let self else { throw EngineError("The engine catalog is gone.") }
            let response = try await self.send(
                EngineRequest(operation: .call, engine: engine, tool: name, arguments: arguments)
            )
            guard let result = response.result else { throw EngineError("The engine returned no result.") }
            return try Self.value(from: result)
        }
    }

    /// The schema as iMCP's type, for the parts of iMCP that read it. Clients get the engine's own schema.
    static func schema(from raw: Value) -> JSONSchema {
        guard let data = try? JSONEncoder().encode(raw),
            let schema = try? JSONDecoder().decode(JSONSchema.self, from: data)
        else { return .object(properties: [:]) }
        return schema
    }

    /// One value for an engine's result: an image, its structured content, or its text.
    static func value(from result: EngineResult) throws -> Value {
        let blocks = result.content.compactMap(\.objectValue)
        let text = blocks.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            .joined(separator: "\n")
        if result.isError {
            if !text.isEmpty { throw EngineError(text) }
            if let structured = result.structuredContent,
                let data = try? JSONEncoder().encode(structured)
            {
                throw EngineError(String(decoding: data, as: UTF8.self))
            }
            throw EngineError("The engine reported an error without a message.")
        }
        for block in blocks where block["type"]?.stringValue == "image" {
            if let encoded = block["data"]?.stringValue, let data = Data(base64Encoded: encoded),
                let mimeType = block["mimeType"]?.stringValue
            {
                return .data(mimeType: mimeType, data)
            }
        }
        if let structured = result.structuredContent { return structured }
        if blocks.count > 1, blocks.contains(where: { $0["type"]?.stringValue != "text" }) {
            return .array(result.content)
        }
        return .string(text)
    }
}
