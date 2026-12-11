import CryptoKit
import Foundation
import MCP
import OSLog
import Security

/// The Mac endpoint and access token the iPhone uses to call Mac tools over HTTP.
///
/// The token is an iMCP access token (`imcp_…`) created in iMCP Settings > Advanced
/// on the Mac, stored in the Keychain. The endpoint is the Mac's public `/mcp` URL
/// (`https://imcp.dev/mcp` via Cloudflare Tunnel, or `http://<tailscale-ip>:4627/mcp`).
/// Plain http is accepted only for local and tailnet addresses (`MobileLink.bearerEndpointProblem`).
struct MacEndpoint: Codable, Equatable, Sendable {
    var url: URL
    var token: String

    private static let service = "co.dododo.iMCP.iOS"
    private static let account = "mac-endpoint"

    static func load() -> MacEndpoint? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data,
            let stored = try? JSONDecoder().decode(MacEndpoint.self, from: data)
        else { return nil }
        // An address saved before the https rule never receives the token; Settings asks for a new one.
        guard MobileLink.bearerEndpointProblem(stored.url) == nil else { return nil }
        return stored
    }

    /// Updates the saved endpoint in place, so a read at the same moment never finds it missing.
    func save() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(self),
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw MacClientError.keychain("The Keychain refused the Mac endpoint (\(status)).")
        }
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Why a Siri tool call got no answer from the Mac. Siri reads the message,
/// so it says what went wrong and what would fix it.
enum MacClientError: Error, CustomLocalizedStringResourceConvertible, CustomStringConvertible {
    case notConfigured
    case notReachable(String)
    case timedOut(String)
    case toolFailed(String)
    case keychain(String)

    var errorDescription: String? { description }

    /// What Siri says. A list is spoken as "a, b and c", and the "i_mcp_" prefix of a
    /// tool name is left out, so a refusal names "list my mac's tools", not an identifier.
    var description: String {
        switch self {
        case .notConfigured:
            "This iPhone isn't set up to call a Mac yet. Pair it with iMCP+ on the Mac, or add the Mac address and an access token in iMCP+ on this device."
        case .notReachable:
            "I couldn't reach your Mac. Check that iMCP+ is open on it and that this phone is connected to it, then try again."
        case .timedOut:
            "Your Mac didn't answer in time. It may be asleep or busy; try again in a moment."
        case .toolFailed(let message):
            Self.spoken(message)
        case .keychain:
            "I couldn't read this phone's connection settings. Open iMCP+ on this device and try again."
        }
    }

    /// Makes a message from the Mac sound like a person: no `i_mcp_` prefixes, no JSON.
    static func spoken(_ message: String) -> String {
        var text =
            message
            .replacingOccurrences(of: "i_mcp_", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "imcp_", with: "", options: .caseInsensitive)
        for token in ["{\"query\":\"budget\"}", "{}", "\"", "{", "}"] {
            text = text.replacingOccurrences(of: token, with: "")
        }
        text = text.replacingOccurrences(of: "  ", with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: description) }
}

/// Calls the Mac's MCP tools for the Siri tool intents.
///
/// Each call is short-lived: it opens one connection, runs one request, and disconnects.
/// A phone with a Mac address and access token uses the Mac's HTTP server. Otherwise a
/// paired Mac serves its read-only tools over the same routes the phone's sync connection
/// uses, with no token to enter.
enum MacMCPClient: Sendable {

    static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "mac-client")

    /// How long a call has in all, finding the Mac and running the request included.
    /// A plain background intent gets about 30 seconds from iOS.
    static let callTimeout: Duration = .seconds(25)

    /// The Mac's tools, as the Mac lists them.
    static func listTools() async throws -> [MCP.Tool] {
        try await listTools(timeout: callTimeout)
    }

    /// The Mac's tools, with a deadline of the caller's. The list can be long, and the tool
    /// that shows it to Siri keeps its own shorter deadline so a slow Mac can't use the turn.
    static func listTools(timeout: Duration) async throws -> [MCP.Tool] {
        let start = ContinuousClock.now
        let tools = try await withClient(timeout: timeout) { client in
            let listed = try await client.listTools()
            // The phone's sync connection is the usual route; don't wait for it to go away.
            await client.disconnect()
            return listed.tools
        }
        MacCallLog.note("listed \(tools.count) tools in \(Self.elapsed(since: start))")
        return tools
    }

    /// Calls one Mac tool with its arguments and returns its JSON result.
    static func callTool(
        _ name: String,
        _ arguments: [String: Value],
        timeout: Duration = callTimeout
    ) async throws -> Value {
        try await callTools([(name, arguments)], timeout: timeout)[0]
    }

    /// Calls several Mac tools in turn on one connection and returns their JSON results in order.
    /// One connection keeps a search that needs two queries inside one call's budget.
    static func callTools(
        _ calls: [(name: String, arguments: [String: Value])],
        timeout: Duration = callTimeout
    ) async throws -> [Value] {
        let start = ContinuousClock.now
        let values = try await withClient(timeout: timeout) { client in
            var values: [Value] = []
            for call in calls {
                let result = try await Self.callResult(client, name: call.name, arguments: call.arguments)
                let value = ToolResultText.value(from: result)
                if result.isError == true {
                    await client.disconnect()
                    throw MacClientError.toolFailed(
                        value.stringValue ?? "The Mac reported that \(MacClientError.spoken(call.name)) failed."
                    )
                }
                values.append(value)
            }
            await client.disconnect()
            return values
        }
        let names = calls.map(\.name).joined(separator: ", ")
        let size = Self.sizeOf(.array(values))
        MacCallLog.note("ran \(names) in \(Self.elapsed(since: start)), \(size) back")
        return values
    }

    /// Calls a tool that changes something, after the person confirmed it in Siri. The call goes over
    /// the pairing with a confirmation signed by this device's key for exactly these arguments,
    /// which the Mac checks before it runs the tool without its own window.
    static func callConfirmedTool(
        _ name: String,
        _ arguments: [String: Value],
        timeout: Duration = callTimeout
    ) async throws -> Value {
        guard let credentials = PhoneCredentials.load() else {
            throw MacClientError.toolFailed(
                "To make changes on your Mac from Siri, pair this iPhone with iMCP+ on the Mac."
            )
        }
        let start = ContinuousClock.now
        let received = SiriWriteConfirmation.asReceived(arguments)
        let confirmation = SiriWriteConfirmation.make(
            tool: name,
            arguments: received,
            device: credentials.device,
            key: SymmetricKey(data: credentials.key)
        )
        let meta = Metadata(additionalFields: [SiriWriteConfirmation.metaKey: confirmation.metaValue])
        let value = try await bounded(timeout, what: "The Mac didn't answer in time.") {
            try await onLAN(credentials, timeout: timeout) { client in
                let result = try await Self.callResult(client, name: name, arguments: received, meta: meta)
                let value = ToolResultText.value(from: result)
                if result.isError == true {
                    throw MacClientError.toolFailed(
                        value.stringValue ?? "The Mac reported that \(MacClientError.spoken(name)) failed."
                    )
                }
                return value
            }
        }
        MacCallLog.note("ran confirmed \(name) in \(Self.elapsed(since: start)), \(Self.sizeOf(value)) back")
        return value
    }

    /// A tool's annotations as the Mac lists them, or nil when the Mac has no tool by that name.
    /// The list is kept for a few minutes, so a run of Siri calls asks for it once.
    static func annotations(of name: String) async throws -> MCP.Tool.Annotations? {
        if let cached = await ToolAnnotationCache.shared.annotations(of: name) { return cached }
        let tools = try await listTools(timeout: MacToolCallBudget.catalog)
        await ToolAnnotationCache.shared.store(tools)
        return tools.first { $0.name == name }?.annotations
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Duration {
        start.duration(to: .now)
    }

    private static func sizeOf(_ value: Value) -> String {
        let bytes = (try? JSONEncoder().encode(value))?.count ?? 0
        return bytes < 1024 ? "\(bytes) bytes" : String(format: "%.1f KB", Double(bytes) / 1024)
    }

    private enum Transport {
        case http(MacEndpoint)
        case lan(PhoneCredentials)
    }

    /// Picks the transport: the HTTP endpoint when configured, otherwise the paired
    /// Mac over the phone's routes. An HTTP call that can't reach the Mac falls back
    /// to the paired routes when the phone is paired.
    private static func resolve() throws -> Transport {
        if let endpoint = MacEndpoint.load() { return .http(endpoint) }
        guard let credentials = PhoneCredentials.load() else { throw MacClientError.notConfigured }
        return .lan(credentials)
    }

    /// Opens a connection to the Mac, runs `request` on it, and closes it, all within `timeout`.
    private static func withClient<T: Sendable>(
        timeout: Duration,
        _ request: @escaping @Sendable (MCP.Client) async throws -> T
    ) async throws -> T {
        switch try resolve() {
        case .http(let endpoint):
            do {
                return try await bounded(timeout, what: "The Mac's address didn't answer in time.") {
                    try await onHTTP(endpoint, request)
                }
            } catch let error as MacClientError where PhoneCredentials.load() != nil {
                switch error {
                case .notReachable(let message), .timedOut(let message):
                    MacCallLog.note("the Mac address failed (\(message)); trying the paired routes")
                    guard let credentials = PhoneCredentials.load() else { throw error }
                    return try await bounded(timeout, what: "The Mac didn't answer in time.") {
                        try await onLAN(credentials, timeout: timeout, request)
                    }
                default:
                    throw error
                }
            }
        case .lan(let credentials):
            return try await bounded(timeout, what: "The Mac didn't answer in time.") {
                try await onLAN(credentials, timeout: timeout, request)
            }
        }
    }

    private static func onLAN<T: Sendable>(
        _ credentials: PhoneCredentials,
        timeout: Duration,
        _ request: @escaping @Sendable (MCP.Client) async throws -> T
    ) async throws -> T {
        let client: MCP.Client
        do {
            client = try await MacLANClient.connect(credentials: credentials)
        } catch let error as MacClientError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MacClientError.notReachable(error.localizedDescription)
        }
        // One exchange per connection: the connect and the request share the budget, and the
        // connection is closed when either is done. A client that only connects (a reachability
        // check) leaves as soon as it has its answer.
        let outcome = await withTaskCancellationHandler {
            await withTaskGroup(of: (T?, Error?).self) { group in
                group.addTask {
                    do { return (try await request(client), nil) } catch { return (nil, error) }
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return (nil, CancellationError()) }
                    await client.disconnect()
                    return (nil, MacClientError.timedOut("The Mac didn't answer in time."))
                }
                let first = await group.next()!
                group.cancelAll()
                _ = await group.next()
                return first
            }
        } onCancel: {
            Task { await client.disconnect() }
        }
        await client.disconnect()
        let (value, failure) = outcome
        if let failure { throw failure }
        return value!
    }

    private static func onHTTP<T: Sendable>(
        _ endpoint: MacEndpoint,
        _ request: @escaping @Sendable (MCP.Client) async throws -> T
    ) async throws -> T {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 60
        let transport = HTTPClientTransport(
            endpoint: endpoint.url,
            configuration: configuration,
            streaming: false,
            requestModifier: { request in
                var request = request
                request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
                return request
            }
        )
        let client = Client(name: "iMCP iOS", version: Bundle.main.shortVersionString ?? "unknown")
        do {
            try await client.connect(transport: transport)
        } catch {
            await client.disconnect()
            await transport.disconnect()
            throw MacClientError.notReachable(error.localizedDescription)
        }
        do {
            let value = try await request(client)
            await client.disconnect()
            await transport.disconnect()
            return value
        } catch let error as MacClientError {
            await client.disconnect()
            await transport.disconnect()
            throw error
        } catch is CancellationError {
            await client.disconnect()
            await transport.disconnect()
            throw CancellationError()
        } catch {
            await client.disconnect()
            await transport.disconnect()
            throw MacClientError.toolFailed(Self.message(for: error))
        }
    }

    /// What Siri should say for an error from the exchange on an open connection.
    private static func message(for error: Error) -> String {
        switch error {
        case let failure as MacClientError:
            return failure.description
        case is CancellationError:
            return "The request to the Mac was cancelled."
        default:
            return "The Mac answered with an error: \(error.localizedDescription)"
        }
    }

    /// Runs `operation`, and gives up with a timed-out error once `timeout` has passed.
    private static func bounded<T: Sendable>(
        _ timeout: Duration,
        what: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw MacClientError.timedOut(what)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// The text a tool returned, as JSON when it is JSON.
    /// Runs several calls on one connection to the Mac, all within `timeout`, for work such as
    /// paging through a list.
    static func session<T: Sendable>(
        timeout: Duration,
        _ body: @escaping @Sendable (MacSession) async throws -> T
    ) async throws -> T {
        try await withClient(timeout: timeout) { client in
            let value = try await body(MacSession(client: client))
            await client.disconnect()
            return value
        }
    }

    /// One open connection to the Mac.
    struct MacSession: Sendable {
        let client: MCP.Client

        /// Calls a tool and returns its JSON result, or throws the Mac's error.
        func call(_ name: String, _ arguments: [String: Value]) async throws -> Value {
            let result = try await MacMCPClient.callResult(client, name: name, arguments: arguments)
            let value = ToolResultText.value(from: result)
            if result.isError == true {
                throw MacClientError.toolFailed(
                    value.stringValue ?? "The Mac reported that \(MacClientError.spoken(name)) failed."
                )
            }
            return value
        }
    }

    /// Calls one tool and returns its whole result, structured content included, which the
    /// client's convenience call drops. The value Siri reads is `ToolResultText`'s.
    static func callResult(
        _ client: MCP.Client,
        name: String,
        arguments: [String: Value],
        meta: Metadata? = nil
    ) async throws -> MCP.CallTool.Result {
        let context: MCP.RequestContext<MCP.CallTool.Result> =
            try await client.callTool(name: name, arguments: arguments, meta: meta)
        return try await context.value
    }

    /// The arguments of a JSON object, as a tool takes them. An empty string is no arguments.
    static func arguments(fromJSON json: String) throws -> [String: Value] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8),
            case .object(let object) = (try? JSONDecoder().decode(Value.self, from: data)) ?? .null
        else {
            throw MacClientError.toolFailed("The arguments must be a JSON object, such as a query, or empty for none.")
        }
        return object
    }
}

/// What each Siri tool call did, for a run on a device. os_log can't be read from a physical
/// device, so every build also appends to the App Group's mac-client.log. Debug builds mirror it
/// into Documents, which devicectl can copy off. It names routes, tools, and durations, and never
/// holds a key or token.
enum MacCallLog {
    private static let queue = DispatchQueue(label: "co.dododo.iMCP.iOS.mac-call-log")
    private static let limit = 256 * 1024
    private static let fileName = "mac-client.log"

    static func note(_ message: String) {
        MacMCPClient.log.info("\(message, privacy: .public)")
        queue.async {
            let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
            guard let directory = MobileAppGroup.containerURL() else { return }
            let url = directory.appendingPathComponent(fileName)
            let old: String
            if FileManager.default.fileExists(atPath: url.path) {
                // Protected while the phone is locked: skip the line rather than start the log over.
                guard let saved = try? Data(contentsOf: url) else { return }
                old = String(decoding: saved, as: UTF8.self)
            } else {
                old = ""
            }
            let kept = old.utf8.count > limit ? "" : old
            let data = Data((kept + line).utf8)
            // Only read on demand while the device is unlocked, so it gets complete protection.
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(fileName)
            #if DEBUG
                try? data.write(to: documents, options: [.atomic, .completeFileProtection])
            #else
                // Release builds don't mirror the log; remove a copy an earlier build left.
                if FileManager.default.fileExists(atPath: documents.path) {
                    try? FileManager.default.removeItem(at: documents)
                }
            #endif
        }
    }
}

/// The Mac's tool annotations from the last list, for deciding which calls need confirming.
actor ToolAnnotationCache {
    static let shared = ToolAnnotationCache()

    private static let lifetime: Duration = .seconds(300)
    private var annotations: [String: MCP.Tool.Annotations] = [:]
    private var listed: ContinuousClock.Instant?

    /// The cached annotations of a tool, or nil when the list is stale or doesn't have it.
    func annotations(of name: String) -> MCP.Tool.Annotations? {
        guard let listed, listed.duration(to: .now) < Self.lifetime else { return nil }
        return annotations[name]
    }

    func store(_ tools: [MCP.Tool]) {
        annotations = Dictionary(tools.map { ($0.name, $0.annotations) }, uniquingKeysWith: { first, _ in first })
        listed = .now
    }
}
