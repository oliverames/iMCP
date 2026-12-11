import Foundation
import Logging
import MCP

/// Why a local Siri tool call failed on this Mac. Siri reads the message aloud,
/// so it states what went wrong in plain language.
enum LocalSiriError: Error, CustomLocalizedStringResourceConvertible, CustomStringConvertible {
    case notReady
    case timedOut
    case toolFailed(String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .notReady:
            "iMCP+ isn't ready yet. Open iMCP+ and make sure it is turned on, then try again."
        case .timedOut:
            "The tool didn't finish in time. Try again in a moment."
        case .toolFailed(let message):
            Self.spoken(message)
        }
    }

    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: description)
    }

    static func spoken(_ text: String) -> String {
        var spoken = text
        if spoken.hasPrefix("i_mcp_") {
            spoken.removeFirst("i_mcp_".count)
        }
        return spoken.replacingOccurrences(of: "_", with: " ")
    }
}

/// An in-process bidirectional MCP transport connecting local Mac AppIntents
/// directly to `ServerNetworkManager`'s `MCP.Server` without network overhead.
private actor LocalSiriPipeTransport: MCP.Transport {
    nonisolated let logger = Logging.Logger(label: "co.dododo.iMCP.siri.local")
    private let incoming: AsyncThrowingStream<Data, Swift.Error>
    private let incomingContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var peer: LocalSiriPipeTransport?
    private var closed = false

    private init() {
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .unbounded)
    }

    static func makePair() async -> (client: LocalSiriPipeTransport, server: LocalSiriPipeTransport) {
        let client = LocalSiriPipeTransport()
        let server = LocalSiriPipeTransport()
        await client.link(to: server)
        await server.link(to: client)
        return (client, server)
    }

    private func link(to other: LocalSiriPipeTransport) {
        peer = other
    }

    func connect() async throws {}

    func disconnect() async {
        guard !closed else { return }
        closed = true
        incomingContinuation.finish()
        let other = peer
        peer = nil
        await other?.peerClosed()
    }

    private func peerClosed() {
        guard !closed else { return }
        closed = true
        incomingContinuation.finish()
        peer = nil
    }

    private func deliver(_ data: Data) {
        guard !closed else { return }
        incomingContinuation.yield(data)
    }

    func send(_ data: Data) async throws {
        guard !closed, let peer else {
            throw LocalSiriError.toolFailed("The local tool session closed before answering.")
        }
        await peer.deliver(data)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        incoming
    }
}

/// Routes macOS 27.3 `@AppIntent(.tool)` calls and Spotlight entity refreshes
/// directly to the running `ServerNetworkManager`, enforcing `SiriToolPolicy`
/// and requiring explicit confirmation before any write tool runs.
actor LocalSiriBridge {
    static let shared = LocalSiriBridge()

    struct Session: Sendable {
        fileprivate let client: MCP.Client

        func listTools() async throws -> [MCP.Tool] {
            var all: [MCP.Tool] = []
            var cursor: String?
            var pages = 0
            repeat {
                let page = try await client.listTools(cursor: cursor)
                all.append(contentsOf: page.tools)
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil && pages < 20
            return all
        }

        func call(_ name: String, _ arguments: [String: Value]) async throws -> Value {
            let (content, isError) = try await client.callTool(name: name, arguments: arguments)
            return try LocalSiriBridge.decodeResult(content: content, isError: isError)
        }
    }

    private var serverProvider: (@Sendable (Bool) async -> MCP.Server)?
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []

    func setServerProvider(_ provider: @escaping @Sendable (Bool) async -> MCP.Server) {
        serverProvider = provider
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForProvider(timeout: Duration = .seconds(5)) async throws -> (@Sendable (Bool) async -> MCP.Server)
    {
        if let serverProvider { return serverProvider }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitReady()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LocalSiriError.notReady
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        guard let serverProvider else { throw LocalSiriError.notReady }
        return serverProvider
    }

    private func awaitReady() async {
        if serverProvider != nil { return }
        await withCheckedContinuation { continuation in
            if serverProvider != nil {
                continuation.resume()
            } else {
                readyWaiters.append(continuation)
            }
        }
    }

    func session<T: Sendable>(
        confirmed: Bool = false,
        timeout: Duration = .seconds(30),
        _ operation: @escaping @Sendable (Session) async throws -> T
    ) async throws -> T {
        let provider = try await waitForProvider()
        let server = await provider(confirmed)
        let (clientTransport, serverTransport) = await LocalSiriPipeTransport.makePair()
        let client = MCP.Client(
            name: "Siri on this Mac",
            version: Bundle.main.shortVersionString ?? "unknown"
        )
        try await server.start(transport: serverTransport)
        do {
            _ = try await client.connect(transport: clientTransport)
        } catch {
            await server.stop()
            await clientTransport.disconnect()
            await serverTransport.disconnect()
            throw error
        }

        do {
            let result = try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask {
                    try await operation(Session(client: client))
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw LocalSiriError.timedOut
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            await client.disconnect()
            await server.stop()
            return result
        } catch {
            await client.disconnect()
            await server.stop()
            throw error
        }
    }

    static func listTools(timeout: Duration = .seconds(12)) async throws -> [MCP.Tool] {
        try await shared.session(confirmed: false, timeout: timeout) { session in
            try await session.listTools()
        }
    }

    static func annotations(of toolName: String) async throws -> MCP.Tool.Annotations? {
        let tools = try await listTools()
        return tools.first(where: { $0.name == toolName })?.annotations
    }

    static func callTool(
        _ name: String,
        _ arguments: [String: Value],
        confirmed: Bool = false,
        timeout: Duration = .seconds(30)
    ) async throws -> Value {
        try await shared.session(confirmed: confirmed, timeout: timeout) { session in
            try await session.call(name, arguments)
        }
    }

    static func callTools(
        _ calls: [(String, [String: Value])],
        timeout: Duration = .seconds(30)
    ) async throws -> [Value] {
        try await shared.session(confirmed: false, timeout: timeout) { session in
            var results: [Value] = []
            for (name, arguments) in calls {
                results.append(try await session.call(name, arguments))
            }
            return results
        }
    }

    static func runToolJSON(
        _ name: String,
        _ arguments: [String: Value],
        confirmed: Bool = false,
        timeout: Duration = .seconds(30)
    ) async throws -> String {
        let value = try await callTool(name, arguments, confirmed: confirmed, timeout: timeout)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func arguments(fromJSON text: String) throws -> [String: Value] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8) else {
            throw LocalSiriError.toolFailed("The arguments weren't valid UTF-8 text.")
        }
        let value: Value
        do {
            value = try JSONDecoder().decode(Value.self, from: data)
        } catch {
            throw LocalSiriError.toolFailed("The arguments weren't valid JSON.")
        }
        guard case .object(let object) = value else {
            throw LocalSiriError.toolFailed("The arguments must be a JSON object.")
        }
        return object
    }

    fileprivate static func decodeResult(content: [MCP.Tool.Content], isError: Bool?) throws -> Value {
        let texts = content.compactMap { item -> String? in
            if case .text(let text, _, _) = item { return text }
            return nil
        }
        let joined = texts.joined(separator: "\n")
        if isError == true {
            throw LocalSiriError.toolFailed(joined.isEmpty ? "The tool returned an error." : joined)
        }
        if let first = texts.first, let data = first.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(Value.self, from: data)
        {
            return decoded
        }
        return .string(joined)
    }
}
