import CryptoKit
import Foundation
import MCP
import OSLog
import Security

/// The Mac endpoint and access token the iPhone uses to call Mac tools over HTTP.
///
/// The token is an iMCP access token (`imcp_…`) created in iMCP Settings > Advanced
/// on the Mac, stored in the Keychain. The endpoint is the Mac's public `/mcp` URL
/// (`https://imcp.dev/mcp` via Cloudflare Tunnel, or `http://<tailscale-host>:4627/mcp`).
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
        return stored
    }

    func save() throws {
        Self.delete()
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(self),
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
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

enum MacClientError: LocalizedError, CustomStringConvertible {
    case notConfigured
    case notReachable(String)
    case toolFailed(String)
    case keychain(String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .notConfigured:
            "This iPhone isn't set up to call the Mac. In iMCP on the Mac, create an access token in Settings > Advanced, then enter the Mac address and token in iMCP on this device."
        case .notReachable(let message):
            "The Mac couldn't be reached: \(message)"
        case .toolFailed(let message):
            message
        case .keychain(let message):
            message
        }
    }
}

/// Calls the Mac's MCP tools over Streamable HTTP `/mcp` with a Keychain access token.
///
/// Each call is short-lived: a background `AppIntent` wakes the app, opens one HTTP
/// session, calls `initialize`, runs the tool, and disconnects. The LAN client-role
/// path over `MobileChannel` is a follow-up (see issue #33); this is the HTTP path.
enum MacMCPClient: Sendable {

    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "mac-client")

    /// The tools the Mac offers, as a JSON object `{tools: [...]}`.
    static func listTools() async throws -> Value {
        return try await call(.listTools)
    }

    /// Calls one Mac tool with a JSON arguments object and returns its JSON result.
    static func callTool(_ name: String, _ argumentsJSON: String) async throws -> Value {
        let args = decodeObject(argumentsJSON)
        return try await call(.callTool(name: name, arguments: args))
    }

    private static func loadEndpoint() -> MacEndpoint? {
        MacEndpoint.load()
    }

    private enum Request {
        case listTools
        case callTool(name: String, arguments: [String: Value])
    }

    private enum Transport {
        case http(MacEndpoint)
        case lan(PhoneCredentials)
    }

    /// Picks the transport: the HTTP endpoint when configured, otherwise the LAN
    /// client-role over the paired device key. An HTTP call that can't reach the Mac
    /// falls back to the LAN path when the phone is paired.
    private static func resolve() throws -> Transport {
        if let endpoint = loadEndpoint() { return .http(endpoint) }
        guard let credentials = PhoneCredentials.load() else { throw MacClientError.notConfigured }
        return .lan(credentials)
    }

    private static func call(_ request: Request) async throws -> Value {
        switch try resolve() {
        case .http(let endpoint):
            do {
                return try await callHTTP(endpoint, request)
            } catch MacClientError.notReachable where PhoneCredentials.load() != nil {
                return try await callLAN(PhoneCredentials.load()!, request)
            }
        case .lan(let credentials):
            return try await callLAN(credentials, request)
        }
    }

    private static func callLAN(_ credentials: PhoneCredentials, _ request: Request) async throws -> Value {
        let client: MCP.Client
        do {
            client = try await MacLANClient.connect(credentials: credentials)
        } catch {
            if error is MacClientError { throw error }
            throw MacClientError.notReachable(error.localizedDescription)
        }
        do {
            switch request {
            case .listTools:
                let listed = try await client.listTools()
                let object: [String: Value] = ["tools": .array(listed.tools.map(toolValue))]
                let data = try JSONEncoder().encode(object)
                await client.disconnect()
                return try JSONDecoder().decode(Value.self, from: data)
            case .callTool(let name, let arguments):
                let (content, isError) = try await client.callTool(name: name, arguments: arguments)
                let value = textValue(content)
                await client.disconnect()
                if isError == true {
                    throw MacClientError.toolFailed(value.stringValue ?? "The tool failed.")
                }
                return value
            }
        } catch {
            await client.disconnect()
            if error is MacClientError { throw error }
            throw MacClientError.notReachable(error.localizedDescription)
        }
    }

    private static func callHTTP(_ endpoint: MacEndpoint, _ request: Request) async throws -> Value {
        let configuration = URLSessionConfiguration.default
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
            switch request {
            case .listTools:
                let listed = try await client.listTools()
                let tools = listed.tools.map(toolValue)
                let object: [String: Value] = ["tools": .array(tools)]
                let data = try JSONEncoder().encode(object)
                await client.disconnect()
                await transport.disconnect()
                return try JSONDecoder().decode(Value.self, from: data)
            case .callTool(let name, let arguments):
                let (content, isError) = try await client.callTool(name: name, arguments: arguments)
                let value = textValue(content)
                await client.disconnect()
                await transport.disconnect()
                if isError == true {
                    throw MacClientError.toolFailed(value.stringValue ?? "The tool failed.")
                }
                return value
            }
        } catch {
            await client.disconnect()
            await transport.disconnect()
            if error is MacClientError { throw error }
            throw MacClientError.notReachable(error.localizedDescription)
        }
    }

    private static func toolValue(_ tool: MCP.Tool) -> Value {
        let data = (try? JSONEncoder().encode(tool)) ?? Data()
        return (try? JSONDecoder().decode(Value.self, from: data)) ?? .object([:])
    }

    private static func textValue(_ content: [MCP.Tool.Content]) -> Value {
        let joined = content.compactMap { item -> String? in
            if case .text(let text, _, _) = item { return text }
            return nil
        }.joined(separator: "\n")
        if let data = joined.data(using: .utf8), let value = try? JSONDecoder().decode(Value.self, from: data) {
            return value
        }
        return .string(joined)
    }

    private static func decodeObject(_ json: String) -> [String: Value] {
        guard let data = json.data(using: .utf8),
            case .object(let object) = (try? JSONDecoder().decode(Value.self, from: data)) ?? .null
        else { return [:] }
        return object
    }
}
