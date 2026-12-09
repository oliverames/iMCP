import Foundation
import JSONSchema
import MCP
import Ontology

public struct Tool: Sendable {
    let name: String
    let description: String
    let inputSchema: JSONSchema
    /// The schema as clients get it, when it comes from elsewhere and `inputSchema` can't hold all of it.
    let rawInputSchema: Value?
    let annotations: MCP.Tool.Annotations
    /// The `_meta` that clients get with the tool, such as the widget that shows its results.
    let meta: [String: Value]?
    private let implementation: @Sendable ([String: Value]) async throws -> Value

    public init<T: Encodable>(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        rawInputSchema: Value? = nil,
        annotations: MCP.Tool.Annotations,
        meta: [String: Value]? = nil,
        implementation: @Sendable @escaping ([String: Value]) async throws -> T
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.rawInputSchema = rawInputSchema
        self.annotations = annotations
        self.meta = meta
        self.implementation = { input in
            let result = try await implementation(input)

            let encoder = JSONEncoder()
            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] =
                TimeZone.current
            encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

            let data = try encoder.encode(result)

            let decoder = JSONDecoder()
            return try decoder.decode(Value.self, from: data)
        }
    }

    public func callAsFunction(_ input: [String: Value]) async throws -> Value {
        try await implementation(input)
    }
}

extension Tool {
    /// The tool as `tools/list` returns it to clients.
    func listing() throws -> MCP.Tool { try listing(extraMeta: [:]) }

    /// The tool's `tools/list` entry with `extraMeta` added to its own `_meta`, which wins where both have a key.
    /// Keys in `removing` are left out of both.
    func listing(extraMeta: [String: Value], removing: Set<String> = []) throws -> MCP.Tool {
        let combined = extraMeta.merging(meta ?? [:]) { _, own in own }.filter { !removing.contains($0.key) }
        return MCP.Tool(
            name: name,
            // Clients show the top-level title in place of the name, as in "Apply Note Edit".
            title: annotations.title,
            description: description,
            inputSchema: try rawInputSchema ?? Value(inputSchema),
            annotations: annotations,
            _meta: combined.isEmpty ? nil : Metadata(additionalFields: combined)
        )
    }

    /// The tool's `tools/list` entry as pretty-printed JSON with sorted keys,
    /// which Settings copies with "Copy Tool Definition".
    ///
    /// This encodes the same value as the server, with the server's options and line breaks added.
    func definitionJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(listing()), as: UTF8.self)
    }
}

/// Information about the tool call in progress.
public enum ToolCallContext {
    /// The client connection that made the call,
    /// so that a tool can tie what it keeps to the connection and remove it when the connection closes.
    @TaskLocal public static var connectionID: UUID?

    /// The name of the client that made the call, for display to the user, when it is known.
    ///
    /// For a connection that iMCP admitted by a verified code signature,
    /// this is the signing identifier, such as `com.anthropic.claude-code`,
    /// which the approval dialog showed.
    /// Otherwise the client reports this name itself, and any process can send any name.
    /// Show it, but do not use it to decide what the call can do.
    @TaskLocal public static var clientName: String?

    /// Whether iMCP verified ``clientName``:
    /// `true` when it's the signing identifier of a client that a verified code signature admitted,
    /// and `false` when the client reported it, or when there's no name.
    /// A window that shows the name can say whether the client chose it.
    @TaskLocal public static var clientNameIsVerified = false

    /// Where a tool that passes on another server's result puts the whole of it.
    @TaskLocal static var reply: ToolReplyBox?

    /// Whether the person already confirmed this change in Siri on their paired iPhone or iPad,
    /// so the Mac must not wait on its own confirmation window.
    ///
    /// Set only for a call from a paired device that allows Siri to make changes, carrying a valid
    /// signed confirmation for exactly that call. The per-service Allow tools that make changes
    /// switches still apply.
    @TaskLocal public static var siriConfirmed: Bool = false

    /// Whether a client's tool call is running, as opposed to iMCP acting on its own (activation, Settings).
    /// A client call must never put up a modal prompt: nobody may be at this Mac, and a modal would block
    /// the call — and on a headless Mac, everything behind it — until someone dismisses it.
    @TaskLocal public static var isClientCall: Bool = false

    /// Whether the caller may use this tool as one that changes things.
    ///
    /// A tool offered as a reader can find, for one call, that it would act outside what reads may do,
    /// such as a Terminal command with a path outside the shared folders. It then needs what a change needs,
    /// and a caller whose access only reads must get no further.
    /// Only `ToolCallApproval.execute` sets it, so a call that didn't come through it can't make changes.
    @TaskLocal public static var mayMakeChanges: Bool = false

    /// Where a tool puts data that only the view of its result reads, such as calendar colors.
    @TaskLocal static var viewData: ToolViewDataBox?
}

/// Data for the view of a tool's result, kept out of the text that the model reads.
final class ToolViewDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: Value] = [:]

    var data: [String: Value] { lock.withLock { stored } }

    func set(_ key: String, _ value: Value) { lock.withLock { stored[key] = value } }
}

/// A JSON-LD document that lists values in `@graph` under one `@context`.
///
/// Return a list as a graph so that its values keep their Schema.org context
/// without each value repeating it.
public struct JSONLDGraph<Element: Encodable>: Encodable {
    /// The values in the graph.
    public var elements: [Element]

    /// Properties of the document that apply to every value, such as attribution.
    public var properties: [String: Value]

    public init(_ elements: [Element], properties: [String: Value] = [:]) {
        self.elements = elements
        self.properties = properties
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode("https://schema.org", forKey: Key("@context"))
        try container.encode(elements, forKey: Key("@graph"))
        for (key, value) in properties {
            try container.encode(value, forKey: Key(key))
        }
    }
}

/// A complete MCP tool result, for a tool that passes on another server's.
struct ToolReply: Sendable, Equatable {
    /// The MCP content blocks.
    var content: [Value]
    var structuredContent: Value?
    var meta: [String: Value]?
    var isError: Bool
}

/// Carries a tool's complete result past the value that the tool returns.
final class ToolReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ToolReply?

    var reply: ToolReply? { lock.withLock { stored } }

    func set(_ reply: ToolReply) { lock.withLock { stored = reply } }
}

/// The text a client reads for a tool's error.
enum ToolErrorText {
    /// The error's own message when it has one, rather than Swift's description of the value,
    /// such as `notShared("Groceries", kind: ...)`.
    static func message(for error: any Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription, !text.isEmpty {
            return text
        }
        return String(describing: error)
    }
}
