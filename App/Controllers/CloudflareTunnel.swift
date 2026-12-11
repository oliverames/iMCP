import AppKit
import Combine
import Darwin
import Foundation
import Network
import OSLog
import Security

private let log = Logger.server

// MARK: - Account & Models

/// Credentials extracted from a `cloudflared` `cert.pem` or entered from a Cloudflare API token.
struct CloudflareAccount: Codable, Equatable, Sendable {
    var accountID: String
    var zoneID: String?
    var apiToken: String

    /// Decodes a `cloudflared` `cert.pem` (or raw base64/JSON payload) into a ``CloudflareAccount``.
    static func parseCertPEM(_ pem: String) throws -> CloudflareAccount {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CloudflareError.invalidCertPEM("The cert.pem content is empty.")
        }

        // Accept raw JSON directly if pasted.
        if trimmed.hasPrefix("{"), let rawData = trimmed.data(using: .utf8),
            let decoded = try? decodeAccountJSON(rawData)
        {
            return decoded
        }

        let lines = trimmed.components(separatedBy: .newlines)
        let payloadLines = lines.filter { line in
            let item = line.trimmingCharacters(in: .whitespaces)
            return !item.isEmpty && !item.hasPrefix("-----BEGIN ") && !item.hasPrefix("-----END ")
        }
        let base64String = payloadLines.joined()
        guard let decodedData = Data(base64Encoded: base64String, options: .ignoreUnknownCharacters) else {
            throw CloudflareError.invalidCertPEM("Could not decode the base64 payload in cert.pem.")
        }
        return try decodeAccountJSON(decodedData)
    }

    static func parseCertPEM(data: Data) throws -> CloudflareAccount {
        guard let text = String(data: data, encoding: .utf8) else {
            throw CloudflareError.invalidCertPEM("The cert.pem file is not valid UTF-8 text.")
        }
        return try parseCertPEM(text)
    }

    private static func decodeAccountJSON(_ data: Data) throws -> CloudflareAccount {
        struct RawPayload: Decodable {
            var accountID: String?
            var zoneID: String?
            var apiToken: String?
            var account_id: String?
            var zone_id: String?
            var api_token: String?
        }
        let raw: RawPayload
        do {
            raw = try JSONDecoder().decode(RawPayload.self, from: data)
        } catch {
            throw CloudflareError.invalidCertPEM("The cert.pem JSON payload is malformed.")
        }

        let accountID = (raw.accountID ?? raw.account_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let apiToken = (raw.apiToken ?? raw.api_token ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let zoneRaw = (raw.zoneID ?? raw.zone_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        guard !accountID.isEmpty, !apiToken.isEmpty else {
            throw CloudflareError.invalidCertPEM("cert.pem must include both accountID and apiToken.")
        }
        return CloudflareAccount(
            accountID: accountID,
            zoneID: zoneRaw.isEmpty ? nil : zoneRaw,
            apiToken: apiToken
        )
    }

    /// The `cert.pem` path inside iMCP's Application Support directory.
    static func containerCertURL(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL {
        URL.applicationSupportDirectory
            .appending(path: bundleIdentifier ?? LocalSocket.appBundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "cloudflared", directoryHint: .isDirectory)
            .appending(path: "cert.pem")
    }

    /// Candidate locations where `cert.pem` may already exist on this Mac.
    static func candidateCertURLs(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> [URL] {
        var candidates: [URL] = [
            containerCertURL(bundleIdentifier: bundleIdentifier),
            URL.applicationSupportDirectory
                .appending(path: "iMCP", directoryHint: .isDirectory)
                .appending(path: "cloudflared", directoryHint: .isDirectory)
                .appending(path: "cert.pem"),
        ]
        if let realHome = realHomeDirectoryURL() {
            candidates.append(realHome.appending(path: ".cloudflared/cert.pem"))
        }
        let currentHome = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cloudflared/cert.pem")
        if !candidates.contains(currentHome) {
            candidates.append(currentHome)
        }
        return candidates
    }

    /// Finds the first readable and valid `cert.pem` among the candidate URLs.
    static func discoverLocalCertAccount(searchURLs: [URL]? = nil) -> (url: URL, account: CloudflareAccount)? {
        let urls = searchURLs ?? candidateCertURLs()
        for url in urls {
            guard FileManager.default.isReadableFile(atPath: url.path),
                let data = try? Data(contentsOf: url),
                let account = try? parseCertPEM(data: data)
            else { continue }
            return (url, account)
        }
        return nil
    }

    private static func realHomeDirectoryURL() -> URL? {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
    }
}

struct CloudflareZone: Codable, Equatable, Identifiable, Sendable {
    struct AccountRef: Codable, Equatable, Sendable {
        let id: String
        let name: String?
    }

    let id: String
    let name: String
    let status: String?
    let account: AccountRef?
}

struct CloudflareAccountInfo: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct CloudflareTunnelRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let status: String?
    let configSrc: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status
        case configSrc = "config_src"
    }
}

struct CloudflareDNSRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let type: String
    let name: String
    let content: String
    let proxied: Bool?
}

struct CloudflareProvisionedTunnel: Equatable, Sendable {
    let tunnelID: String
    let tunnelName: String
    let hostname: String
    let runToken: String
}

// MARK: - Errors

enum CloudflareError: LocalizedError, Equatable, Sendable {
    case invalidCertPEM(String)
    case missingToken
    case missingAccountID
    case missingBinary
    case loginFailed(String)
    case processExited(Int32, String)
    case apiError(statusCode: Int, code: Int?, message: String)
    case conflictingDNSRecord(hostname: String, type: String)
    case invalidHostname
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidCertPEM(let reason):
            reason
        case .missingToken:
            "Enter a Cloudflare API token or log in with Cloudflare first."
        case .missingAccountID:
            "Couldn't determine your Cloudflare account ID from this token."
        case .missingBinary:
            "cloudflared wasn't found. Install it with `brew install cloudflared`."
        case .loginFailed(let reason):
            "Cloudflare login didn't finish: \(reason)"
        case .processExited(let status, let detail):
            detail.isEmpty
                ? "cloudflared stopped unexpectedly (exit code \(status))."
                : "cloudflared stopped (exit code \(status)): \(detail)"
        case .apiError(_, _, let message):
            "Cloudflare API error: \(message)"
        case .conflictingDNSRecord(let hostname, let type):
            "A \(type) DNS record already exists for \(hostname). Remove it or pick another hostname."
        case .invalidHostname:
            "Enter a valid subdomain or hostname for your Cloudflare domain."
        case .invalidResponse:
            "Cloudflare returned an unexpected response."
        }
    }
}

// MARK: - Cloudflare v4 REST API Client

/// A JSON value kept as is, so a configuration can be read, changed in one place,
/// and written back without losing the fields this app doesn't model.
enum CloudflareJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([CloudflareJSON])
    case object([String: CloudflareJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([CloudflareJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: CloudflareJSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// Direct Cloudflare v4 REST API client built on URLSession.
struct CloudflareAPIClient: Sendable {
    typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let baseURL = URL(string: "https://api.cloudflare.com/client/v4")!

    let apiToken: String
    let transport: HTTPTransport

    init(
        apiToken: String,
        transport: @escaping HTTPTransport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.apiToken = apiToken
        self.transport = transport
    }

    // MARK: Zones & Accounts

    func listZones() async throws -> [CloudflareZone] {
        try await request(method: "GET", path: "zones", query: ["status": "active", "per_page": "50"])
    }

    func getZone(id: String) async throws -> CloudflareZone {
        let encoded = Self.pathComponent(id)
        return try await request(method: "GET", path: "zones/\(encoded)")
    }

    func listAccounts() async throws -> [CloudflareAccountInfo] {
        try await request(method: "GET", path: "accounts", query: ["per_page": "50"])
    }

    /// Discovers zones using `/zones`, falling back to `/zones/{zoneID}` when a cert.pem token
    /// is scoped to a single zone.
    func discoverZones(preferredZoneID: String? = nil) async throws -> [CloudflareZone] {
        do {
            let zones = try await listZones()
            if !zones.isEmpty { return zones }
        } catch {
            if let preferredZoneID, !preferredZoneID.isEmpty {
                return [try await getZone(id: preferredZoneID)]
            }
            throw error
        }
        if let preferredZoneID, !preferredZoneID.isEmpty {
            return [try await getZone(id: preferredZoneID)]
        }
        return []
    }

    // MARK: Tunnels

    func listTunnels(accountID: String, name: String) async throws -> [CloudflareTunnelRecord] {
        try await request(
            method: "GET",
            path: "accounts/\(Self.pathComponent(accountID))/cfd_tunnel",
            query: ["name": name, "is_deleted": "false"]
        )
    }

    func createTunnel(accountID: String, name: String) async throws -> CloudflareTunnelRecord {
        struct Body: Encodable {
            let name: String
            let config_src: String
        }
        return try await request(
            method: "POST",
            path: "accounts/\(Self.pathComponent(accountID))/cfd_tunnel",
            body: Body(name: name, config_src: "cloudflare")
        )
    }

    /// Adds this hostname's rule to the tunnel's ingress without disturbing the rest of the
    /// configuration. The configuration is read and written back as raw JSON, so each rule's
    /// `path` and `originRequest`, the top-level `originRequest` and `warp-routing`, and any
    /// field Cloudflare adds later survive. Only the rule for this hostname that has no path
    /// is replaced or inserted.
    ///
    /// A failed read aborts: writing over a configuration that could not be read would wipe
    /// an adopted tunnel's ingress. A tunnel with no configuration yet (a null result or a
    /// null `config`) is empty.
    func configureTunnelIngress(
        accountID: String,
        tunnelID: String,
        hostname: String,
        serviceURL: String
    ) async throws {
        struct Current: Decodable {
            let config: CloudflareJSON?
        }
        struct Body: Encodable {
            let config: CloudflareJSON
        }
        let path = "accounts/\(Self.pathComponent(accountID))/cfd_tunnel/\(Self.pathComponent(tunnelID))/configurations"
        let normalizedHost = FunnelPolicy.normalizedHost(hostname)

        let current: Current? = try await requestOptional(method: "GET", path: path)
        var config: [String: CloudflareJSON] = [:]
        if case .object(let existing)? = current?.config { config = existing }
        var rules: [CloudflareJSON] = []
        if case .array(let existing)? = config["ingress"] { rules = existing }

        func hostName(of rule: CloudflareJSON) -> String? {
            guard case .object(let fields) = rule, case .string(let host)? = fields["hostname"] else {
                return nil
            }
            return FunnelPolicy.normalizedHost(host)
        }
        func hasPath(_ rule: CloudflareJSON) -> Bool {
            guard case .object(let fields) = rule, case .string(let path)? = fields["path"] else {
                return false
            }
            return !path.isEmpty
        }

        // The catch-all is the rule with neither a hostname nor a path. It stays last.
        let catchAllIndex = rules.firstIndex { rule in
            guard case .object(let fields) = rule else { return false }
            return fields["hostname"] == nil && fields["path"] == nil
        }
        let catchAll =
            catchAllIndex.map { rules[$0] }
            ?? .object(["service": .string("http_status:404")])
        if let catchAllIndex { rules.remove(at: catchAllIndex) }

        // Drop this hostname's old catch-for-the-host rule, but keep its path-specific rules.
        rules.removeAll { hostName(of: $0) == normalizedHost && !hasPath($0) }
        // The new rule goes after the host's path rules, which cloudflared must match first.
        let insertAt = rules.lastIndex { hostName(of: $0) == normalizedHost }.map { $0 + 1 } ?? 0
        rules.insert(
            .object(["hostname": .string(hostname), "service": .string(serviceURL)]),
            at: insertAt
        )
        rules.append(catchAll)

        config["ingress"] = .array(rules)
        let _: EmptyResult? = try await requestOptional(
            method: "PUT",
            path: path,
            body: Body(config: .object(config))
        )
    }

    func tunnelToken(accountID: String, tunnelID: String) async throws -> String {
        try await request(
            method: "GET",
            path: "accounts/\(Self.pathComponent(accountID))/cfd_tunnel/\(Self.pathComponent(tunnelID))/token"
        )
    }

    // MARK: DNS

    func listDNSRecords(zoneID: String, name: String) async throws -> [CloudflareDNSRecord] {
        try await request(
            method: "GET",
            path: "zones/\(Self.pathComponent(zoneID))/dns_records",
            query: ["name": name]
        )
    }

    func createDNSRecord(
        zoneID: String,
        type: String = "CNAME",
        name: String,
        content: String,
        proxied: Bool = true
    ) async throws -> CloudflareDNSRecord {
        struct Body: Encodable {
            let type: String
            let name: String
            let content: String
            let proxied: Bool
            let ttl: Int
        }
        return try await request(
            method: "POST",
            path: "zones/\(Self.pathComponent(zoneID))/dns_records",
            body: Body(type: type, name: name, content: content, proxied: proxied, ttl: 1)
        )
    }

    func updateDNSRecord(
        zoneID: String,
        recordID: String,
        type: String = "CNAME",
        name: String,
        content: String,
        proxied: Bool = true
    ) async throws -> CloudflareDNSRecord {
        struct Body: Encodable {
            let type: String
            let name: String
            let content: String
            let proxied: Bool
            let ttl: Int
        }
        return try await request(
            method: "PUT",
            path: "zones/\(Self.pathComponent(zoneID))/dns_records/\(Self.pathComponent(recordID))",
            body: Body(type: type, name: name, content: content, proxied: proxied, ttl: 1)
        )
    }

    /// How provisioning treats a hostname's DNS record.
    enum DNSClaim: Sendable, Equatable {
        /// Create the record, or keep it if it already points at this tunnel. Refuse any other record.
        case createOnly
        /// Leave DNS alone: the hub Worker answers at the hostname and forwards to this tunnel.
        case skip
    }

    @discardableResult
    func ensureProxiedCNAME(
        zoneID: String,
        hostname: String,
        tunnelID: String
    ) async throws -> CloudflareDNSRecord {
        let normalized = FunnelPolicy.normalizedHost(hostname)
        let target = "\(tunnelID).cfargotunnel.com"
        let existing = try await listDNSRecords(zoneID: zoneID, name: normalized)

        if let cname = existing.first(where: { $0.type.uppercased() == "CNAME" }) {
            let existingTarget = FunnelPolicy.normalizedHost(cname.content)
            if existingTarget == target {
                if cname.proxied == true { return cname }
                return try await updateDNSRecord(
                    zoneID: zoneID,
                    recordID: cname.id,
                    name: normalized,
                    content: target,
                    proxied: true
                )
            }
            // Never silently overwrite a CNAME pointing to a different target.
            throw CloudflareError.conflictingDNSRecord(hostname: normalized, type: "CNAME")
        }
        if let conflict = existing.first {
            throw CloudflareError.conflictingDNSRecord(hostname: normalized, type: conflict.type)
        }
        return try await createDNSRecord(zoneID: zoneID, name: normalized, content: target, proxied: true)
    }

    // MARK: End-to-End Provisioning

    /// Creates or adopts the per-Mac tunnel, configures its ingress to `http://127.0.0.1:<localPort>`,
    /// ensures the proxied DNS CNAME record points to the tunnel, and returns the tunnel run token.
    ///
    /// - Parameters:
    ///   - dnsClaim: How to treat `hostname`'s DNS record. The hub's shared hostname uses `.skip`: the Worker holds it.
    ///   - nodeHostname: This Mac's own address, which the hub forwards to, served by the same tunnel.
    func provisionTunnel(
        accountID: String,
        zoneID: String,
        hostname: String,
        tunnelName: String,
        localPort: UInt16,
        dnsClaim: DNSClaim = .createOnly,
        nodeHostname: (hostname: String, zoneID: String)? = nil,
        ingressOnlyHostnames: [String] = []
    ) async throws -> CloudflareProvisionedTunnel {
        let normalizedHost = FunnelPolicy.normalizedHost(hostname)
        guard !normalizedHost.isEmpty else { throw CloudflareError.invalidHostname }

        let existing = try await listTunnels(accountID: accountID, name: tunnelName)
        let tunnel: CloudflareTunnelRecord
        if let adopted = existing.first(where: { $0.name == tunnelName }) {
            tunnel = adopted
        } else {
            tunnel = try await createTunnel(accountID: accountID, name: tunnelName)
        }

        try await configureTunnelIngress(
            accountID: accountID,
            tunnelID: tunnel.id,
            hostname: normalizedHost,
            serviceURL: "http://127.0.0.1:\(localPort)"
        )
        let node = nodeHostname.map { (FunnelPolicy.normalizedHost($0.hostname), $0.zoneID) }
        if let (nodeHost, _) = node, !nodeHost.isEmpty, nodeHost != normalizedHost {
            try await configureTunnelIngress(
                accountID: accountID,
                tunnelID: tunnel.id,
                hostname: nodeHost,
                serviceURL: "http://127.0.0.1:\(localPort)"
            )
        }
        // Old addresses keep their DNS record (in a zone this token may not reach); only the port moves.
        for extra in ingressOnlyHostnames.map(FunnelPolicy.normalizedHost)
        where !extra.isEmpty && extra != normalizedHost {
            try await configureTunnelIngress(
                accountID: accountID,
                tunnelID: tunnel.id,
                hostname: extra,
                serviceURL: "http://127.0.0.1:\(localPort)"
            )
        }
        if dnsClaim != .skip {
            try await ensureProxiedCNAME(zoneID: zoneID, hostname: normalizedHost, tunnelID: tunnel.id)
        }
        if let (nodeHost, nodeZoneID) = node, !nodeHost.isEmpty, nodeHost != normalizedHost {
            try await ensureProxiedCNAME(zoneID: nodeZoneID, hostname: nodeHost, tunnelID: tunnel.id)
        }
        let runToken = try await tunnelToken(accountID: accountID, tunnelID: tunnel.id)

        return CloudflareProvisionedTunnel(
            tunnelID: tunnel.id,
            tunnelName: tunnel.name,
            hostname: normalizedHost,
            runToken: runToken
        )
    }

    // MARK: Request Plumbing

    private struct EmptyBody: Encodable {}
    private struct EmptyResult: Decodable {}

    private struct Envelope<ResultType: Decodable>: Decodable {
        struct APIError: Decodable {
            let code: Int?
            let message: String?
        }

        let success: Bool
        let errors: [APIError]?
        let result: ResultType?
    }

    private func request<ResultType: Decodable>(
        method: String,
        path: String,
        query: [String: String] = [:]
    ) async throws -> ResultType {
        try await request(method: method, path: path, query: query, body: EmptyBody?.none)
    }

    private func request<ResultType: Decodable, Body: Encodable>(
        method: String,
        path: String,
        query: [String: String] = [:],
        body: Body?
    ) async throws -> ResultType {
        guard
            let result: ResultType = try await requestOptional(
                method: method,
                path: path,
                query: query,
                body: body
            )
        else {
            throw CloudflareError.invalidResponse
        }
        return result
    }

    private func requestOptional<ResultType: Decodable>(
        method: String,
        path: String,
        query: [String: String] = [:]
    ) async throws -> ResultType? {
        try await requestOptional(method: method, path: path, query: query, body: EmptyBody?.none)
    }

    private func requestOptional<ResultType: Decodable, Body: Encodable>(
        method: String,
        path: String,
        query: [String: String] = [:],
        body: Body?
    ) async throws -> ResultType? {
        var components = URLComponents(url: Self.baseURL.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw CloudflareError.invalidResponse }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONEncoder().encode(body)
        }

        let (data, response) = try await transport(urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw CloudflareError.invalidResponse
        }

        if let envelope = try? JSONDecoder().decode(Envelope<ResultType>.self, from: data) {
            if envelope.success, (200 ..< 300).contains(http.statusCode) {
                return envelope.result
            }
            let firstError = envelope.errors?.first
            let message = firstError?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw CloudflareError.apiError(
                statusCode: http.statusCode,
                code: firstError?.code,
                message: message
            )
        }

        guard (200 ..< 300).contains(http.statusCode) else {
            throw CloudflareError.apiError(
                statusCode: http.statusCode,
                code: nil,
                message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            )
        }
        throw CloudflareError.invalidResponse
    }

    private static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }
}

// MARK: - Keychain Credential Storage

protocol CloudflareSecretStorage: Sendable {
    func load() throws -> CloudflareAccount?
    func save(_ account: CloudflareAccount) throws
    func clear() throws
}

final class InMemoryCloudflareSecretStorage: CloudflareSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var account: CloudflareAccount?

    init(account: CloudflareAccount? = nil) {
        self.account = account
    }

    func load() throws -> CloudflareAccount? {
        lock.withLock { account }
    }

    func save(_ account: CloudflareAccount) throws {
        lock.withLock { self.account = account }
    }

    func clear() throws {
        lock.withLock { account = nil }
    }
}

struct KeychainCloudflareSecretStorage: CloudflareSecretStorage {
    private var baseQuery: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).cloudflare",
            kSecAttrAccount: "cloudflare-account",
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    func load() throws -> CloudflareAccount? {
        var query = baseQuery
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
        guard let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(errSecDecode)
        }
        return try JSONDecoder().decode(CloudflareAccount.self, from: data)
    }

    func save(_ account: CloudflareAccount) throws {
        let data = try JSONEncoder().encode(account)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = baseQuery
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func clear() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainClientRecordStorage.Error.status(status)
        }
        try? clearRunToken()
    }

    private var runTokenQuery: [CFString: Any] {
        var query = baseQuery
        query[kSecAttrAccount] = "cloudflare-run-token"
        return query
    }

    func loadRunToken() throws -> String? {
        var query = runTokenQuery
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveRunToken(_ token: String) throws {
        guard let data = token.data(using: .utf8) else { return }
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = runTokenQuery
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func clearRunToken() throws {
        let status = SecItemDelete(runTokenQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainClientRecordStorage.Error.status(status)
        }
    }
}

// MARK: - cloudflared Process Runner

protocol CloudflareProcessHandle: AnyObject, Sendable {
    func terminate()
}

protocol CloudflareProcessRunner: Sendable {
    func findBinary() -> URL?
    func runBrowserLogin(origincertURL: URL) async throws -> CloudflareAccount
    func startTunnel(
        runToken: String,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws -> any CloudflareProcessHandle
}

final class SystemCloudflareProcessRunner: CloudflareProcessRunner, @unchecked Sendable {
    static let candidatePaths = [
        "/opt/homebrew/bin/cloudflared",
        "/usr/local/bin/cloudflared",
        "/usr/bin/cloudflared",
        "/opt/local/bin/cloudflared",
    ]

    private let bundleURL: URL
    private let fallbackPaths: [String]
    private let isTrusted: (URL) -> Bool

    /// `cloudflared` receives the tunnel token, so it is the copy sealed inside this app.
    /// Debug builds may fall back to one installed elsewhere only when no copy is bundled
    /// and that one is signed by this app's own team; Homebrew's ad hoc signed copy doesn't qualify,
    /// since any process of the user can replace it. Release builds never fall back.
    init(
        bundleURL: URL = Bundle.main.bundleURL,
        fallbackPaths: [String]? = nil,
        isTrusted: @escaping (URL) -> Bool = { SystemCloudflareProcessRunner.isSignedByOwnTeam($0) }
    ) {
        self.bundleURL = bundleURL
        self.fallbackPaths = fallbackPaths ?? Self.defaultFallbackPaths
        self.isTrusted = isTrusted
    }

    private static var defaultFallbackPaths: [String] {
        #if DEBUG
            let searchPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            return candidatePaths + searchPath.map { String($0) + "/cloudflared" }
        #else
            return []
        #endif
    }

    func findBinary() -> URL? {
        for bundled in [
            bundleURL.appending(path: "Contents/MacOS/cloudflared"),
            bundleURL.appending(path: "Contents/Helpers/cloudflared"),
        ] where FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        for path in fallbackPaths where FileManager.default.isExecutableFile(atPath: path) {
            let candidate = URL(fileURLWithPath: path)
            if isTrusted(candidate) { return candidate }
        }
        return nil
    }

    /// Whether the program at `url` has a valid signature from the team that signed this app.
    static func isSignedByOwnTeam(_ url: URL) -> Bool {
        guard let team = HomeHelperIdentity.ownTeamIdentifier() else { return false }
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
            SecRequirementCreateWithString(
                "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString,
                [],
                &requirement
            ) == errSecSuccess,
            let requirement
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    func runBrowserLogin(origincertURL: URL) async throws -> CloudflareAccount {
        guard let binary = findBinary() else {
            throw CloudflareError.missingBinary
        }

        let directory = origincertURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let process = Process()
        process.executableURL = binary
        process.arguments = ["tunnel", "--origincert", origincertURL.path, "login"]
        var env = ProcessInfo.processInfo.environment
        env["TUNNEL_ORIGIN_CERT"] = origincertURL.path
        env["NO_AUTOUPDATE"] = "true"
        process.environment = env

        final class TailBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data) {
                lock.withLock {
                    data.append(chunk)
                    if data.count > 8192 {
                        data = data.suffix(8192)
                    }
                }
            }
            func string() -> String {
                lock.withLock { String(decoding: data, as: UTF8.self) }
            }
        }
        let stderrPipe = Pipe()
        let stderrTail = TailBuffer()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            stderrTail.append(chunk)
        }
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        final class ProcessStartGate: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var cancelled = false

            func tryStart(_ process: Process) -> Bool {
                lock.withLock {
                    guard !cancelled else { return false }
                    started = true
                    return true
                }
            }

            func cancel(_ process: Process) {
                let shouldTerminate = lock.withLock { () -> Bool in
                    cancelled = true
                    return started
                }
                if shouldTerminate, process.isRunning {
                    process.terminate()
                }
            }

            func isCancelled() -> Bool {
                lock.withLock { cancelled }
            }
        }
        let startGate = ProcessStartGate()

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { proc in
                    let reader = stderrPipe.fileHandleForReading
                    reader.readabilityHandler = nil
                    if let remaining = try? reader.readToEnd(), !remaining.isEmpty {
                        stderrTail.append(remaining)
                    }
                    continuation.resume(returning: proc.terminationStatus)
                }
                guard startGate.tryStart(process) else {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    process.terminationHandler = nil
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    try process.run()
                    if startGate.isCancelled(), process.isRunning {
                        process.terminate()
                    }
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            startGate.cancel(process)
        }

        if startGate.isCancelled() || Task.isCancelled {
            throw CancellationError()
        }

        let errText = stderrTail.string().trimmingCharacters(in: .whitespacesAndNewlines)

        guard status == 0 else {
            throw CloudflareError.loginFailed(errText.isEmpty ? "exit code \(status)" : lastLine(of: errText))
        }
        guard FileManager.default.isReadableFile(atPath: origincertURL.path) else {
            throw CloudflareError.loginFailed("cert.pem was not created at \(origincertURL.path).")
        }
        let data = try Data(contentsOf: origincertURL)
        return try CloudflareAccount.parseCertPEM(data: data)
    }

    func startTunnel(
        runToken: String,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws -> any CloudflareProcessHandle {
        guard let binary = findBinary() else {
            throw CloudflareError.missingBinary
        }

        let process = Process()
        process.executableURL = binary
        process.arguments = ["tunnel", "--no-autoupdate", "run"]
        var env = ProcessInfo.processInfo.environment
        // Pass the run token via environment so it doesn't appear in process argument lists.
        env["TUNNEL_TOKEN"] = runToken
        env["NO_AUTOUPDATE"] = "true"
        process.environment = env

        let stderrPipe = Pipe()
        let outputLock = NSLock()
        var stderrTail = Data()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            outputLock.withLock {
                stderrTail.append(chunk)
                if stderrTail.count > 4096 {
                    stderrTail = stderrTail.suffix(4096)
                }
            }
        }
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        let handle = ProcessHandle(process: process)
        process.terminationHandler = { proc in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let tail = outputLock.withLock { String(decoding: stderrTail, as: UTF8.self) }
            let summary = Self.lastLine(of: tail)
            if !handle.wasExplicitlyStopped {
                onExit(proc.terminationStatus, summary)
            }
        }
        try process.run()
        return handle
    }

    private static func lastLine(of text: String) -> String {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty } ?? ""
    }

    private func lastLine(of text: String) -> String {
        Self.lastLine(of: text)
    }

    private final class ProcessHandle: CloudflareProcessHandle, @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private var stopped = false

        init(process: Process) {
            self.process = process
        }

        var wasExplicitlyStopped: Bool { lock.withLock { stopped } }

        func terminate() {
            lock.withLock { stopped = true }
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

// MARK: - CloudflareTunnelController

/// Manages Cloudflare Tunnel authentication, zone discovery, API provisioning, and `cloudflared` lifecycle.
@MainActor
final class CloudflareTunnelController: ObservableObject {
    enum State: Equatable, Sendable {
        case off
        case loggingIn
        case discoveringZones
        case ready
        case provisioning
        case connected(url: String, tunnelName: String, tunnelID: String)
        case failed(String)

        var activeURL: String? {
            if case .connected(let url, _, _) = self { url } else { nil }
        }
    }

    private enum DefaultsKey {
        static let enabled = "cloudflareTunnelEnabled"
        static let hostname = "cloudflareTunnelHostname"
        static let zoneID = "cloudflareTunnelZoneID"
        static let tunnelID = "cloudflareTunnelID"
        static let tunnelName = "cloudflareTunnelName"
        static let signedInWithToken = "cloudflareSignedInWithToken"
        static let legacyHostnames = "cloudflareLegacyHostnames"
    }

    @Published private(set) var state: State = .off
    @Published private(set) var account: CloudflareAccount?
    @Published private(set) var zones: [CloudflareZone] = []
    @Published var selectedZoneID: String {
        didSet {
            defaults.set(selectedZoneID, forKey: DefaultsKey.zoneID)
            updateDraftForSelectedZone(previousZoneID: oldValue)
        }
    }
    @Published var hostnameDraft: String = ""
    /// Whether the saved account came from a pasted API token, so the screen can offer to remove it.
    @Published private(set) var isSignedInWithToken = false
    @Published private(set) var detectedCertURL: URL?
    @Published private(set) var isBinaryAvailable: Bool

    @Published private(set) var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: DefaultsKey.enabled)
        }
    }
    @Published private(set) var configuredHostname: String {
        didSet {
            defaults.set(configuredHostname, forKey: DefaultsKey.hostname)
        }
    }

    /// Notified whenever the desired public Cloudflare hostname becomes active or nil.
    var onActiveHostnameChanged: ((String?) -> Void)?
    /// Off for a copy of the app that only draws screens: a second `cloudflared` on the same tunnel
    /// takes connections meant for the real app.
    var canRun = true

    /// This Mac's own address in the hub, such as `macbook-pro.imcp.dev`. Served by the same tunnel.
    /// While it is set, the shared hostname belongs to the hub Worker: the tunnel serves it but leaves its DNS alone.
    @Published private(set) var nodeHostname: String?

    /// Addresses that this Mac served before, kept working until the owner stops them.
    /// Only their ingress is updated; their DNS records stay as they are.
    @Published private(set) var legacyHostnames: [String] = []

    /// Stops serving an old address. Its DNS record and ingress rule stay in Cloudflare but lead nowhere.
    func stopServingLegacyHostname(_ host: String) {
        legacyHostnames.removeAll { $0 == host }
        defaults.set(legacyHostnames, forKey: DefaultsKey.legacyHostnames)
        onActiveHostnameChanged?(activeHostname)
    }

    /// Every other address that the tunnel serves for this Mac: its own hub address and old addresses.
    var activeAliasHostnames: [String] {
        guard isEnabled, account != nil else { return [] }
        return ([activeNodeHostname].compactMap { $0 } + legacyHostnames.map(FunnelPolicy.normalizedHost))
            .filter { !$0.isEmpty && $0 != activeHostname }
    }

    /// This Mac's own address, while the tunnel is meant to be up.
    var activeNodeHostname: String? {
        guard isEnabled, account != nil, let nodeHostname else { return nil }
        let normalized = FunnelPolicy.normalizedHost(nodeHostname)
        return normalized.isEmpty || normalized == activeHostname ? nil : normalized
    }

    /// Sets this Mac's own address in the hub. A new address provisions the tunnel again.
    func configureHub(nodeHostname: String?) {
        let normalized = nodeHostname.map(FunnelPolicy.normalizedHost).flatMap { $0.isEmpty ? nil : $0 }
        guard normalized != self.nodeHostname else { return }
        self.nodeHostname = normalized
        onActiveHostnameChanged?(activeHostname)
        if isEnabled, let port = currentLoopbackPort {
            connectTask?.cancel()
            connectTask = Task { [weak self] in await self?.connect(localPort: port) }
        }
    }

    private func zoneContaining(_ host: String) -> CloudflareZone? {
        let host = FunnelPolicy.normalizedHost(host)
        return zones.first { zone in
            let zoneName = FunnelPolicy.normalizedHost(zone.name)
            return host == zoneName || host.hasSuffix(".\(zoneName)")
        }
    }

    /// The normalized hostname currently configured for public traffic when enabled.
    var activeHostname: String? {
        guard isEnabled, account != nil else { return nil }
        let normalized = FunnelPolicy.normalizedHost(configuredHostname)
        return normalized.isEmpty ? nil : normalized
    }

    let defaultTunnelName: String

    private let secretStorage: any CloudflareSecretStorage
    private let defaults: UserDefaults
    private let httpTransport: CloudflareAPIClient.HTTPTransport
    private let processRunner: any CloudflareProcessRunner
    private let containerCertURL: URL
    private let certSearchURLs: [URL]

    private var processHandle: (any CloudflareProcessHandle)?
    private var currentLoopbackPort: UInt16?
    private var connectTask: Task<Void, Never>?
    private var generation = 0
    private var tunnelStartedAt: Date?
    private var consecutiveRestarts = 0
    private var wakeObserver: (any NSObjectProtocol)?
    private var pathMonitor: NWPathMonitor?
    private var wasOnline = true

    init(
        secretStorage: any CloudflareSecretStorage = KeychainCloudflareSecretStorage(),
        defaults: UserDefaults = .standard,
        httpTransport: @escaping CloudflareAPIClient.HTTPTransport = { try await URLSession.shared.data(for: $0) },
        processRunner: any CloudflareProcessRunner = SystemCloudflareProcessRunner(),
        containerCertURL: URL = CloudflareAccount.containerCertURL(),
        certSearchURLs: [URL]? = nil,
        computerName: String? = Host.current().localizedName
    ) {
        self.secretStorage = secretStorage
        self.defaults = defaults
        self.httpTransport = httpTransport
        self.processRunner = processRunner
        self.containerCertURL = containerCertURL
        self.certSearchURLs = certSearchURLs ?? CloudflareAccount.candidateCertURLs()
        self.defaultTunnelName = Self.defaultTunnelName(computerName: computerName)

        if defaults === UserDefaults.standard && certSearchURLs == nil {
            DevBootstrap.seedMacDefaultsAndCertIfNeeded(defaults: defaults, containerCertURL: containerCertURL)
            // The bootstrap moved to a new hostname and account: replace the account saved for the old one.
            if defaults.bool(forKey: DevBootstrap.macReplaceCloudflareAccountKey) {
                if let data = DevBootstrap.cloudflareCertData,
                    let account = try? CloudflareAccount.parseCertPEM(data: data)
                {
                    try? secretStorage.save(account)
                }
                defaults.removeObject(forKey: DevBootstrap.macReplaceCloudflareAccountKey)
            }
            if let token = DevBootstrap.cloudflareTunnelToken,
                let keychain = secretStorage as? KeychainCloudflareSecretStorage,
                (try? keychain.loadRunToken()) == nil
            {
                try? keychain.saveRunToken(token)
            }
        }

        let savedHostname = defaults.string(forKey: DefaultsKey.hostname) ?? ""
        self.isEnabled = defaults.bool(forKey: DefaultsKey.enabled)
        self.configuredHostname = savedHostname
        self.selectedZoneID = defaults.string(forKey: DefaultsKey.zoneID) ?? ""
        self.hostnameDraft = savedHostname
        self.isBinaryAvailable = processRunner.findBinary() != nil

        self.isSignedInWithToken = defaults.bool(forKey: DefaultsKey.signedInWithToken)
        self.legacyHostnames = defaults.stringArray(forKey: DefaultsKey.legacyHostnames) ?? []
        restoreInitialState()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnectAfterWake() }
        }
        // A tunnel that failed while the network was down starts again when it comes back.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cameBack = online && !self.wasOnline
                self.wasOnline = online
                if cameBack { self.reconnectAfterNetworkReturns() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "imcp.cloudflare.path"))
        pathMonitor = monitor
    }

    deinit {
        pathMonitor?.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// Whether the tunnel is meant to be up but isn't, and isn't already starting.
    private var needsReconnect: Bool {
        guard isEnabled, account != nil, processHandle == nil else { return false }
        if case .failed = state { return true }
        return false
    }

    private func reconnectAfterNetworkReturns() {
        guard needsReconnect else { return }
        log.notice("Network is back, reconnecting Cloudflare Tunnel")
        consecutiveRestarts = 0
        reconnectNow()
    }

    /// Zone discovery comes first when it never finished, since `connect` waits for it.
    private func reconnectNow() {
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            guard let self else { return }
            if self.zones.isEmpty {
                await self.refreshZones()
            } else if let port = self.currentLoopbackPort {
                await self.connect(localPort: port)
            }
        }
    }

    /// After discovery or provisioning failed (offline at launch, a dropped connection),
    /// tries again with the same growing delays as a tunnel that exited.
    private func retryAfterFailure() {
        guard isEnabled, account != nil, processHandle == nil else { return }
        let delay = Self.restartDelays[min(consecutiveRestarts, Self.restartDelays.count - 1)]
        consecutiveRestarts += 1
        log.notice("Retrying Cloudflare Tunnel in \(delay, privacy: .public) seconds")
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.needsReconnect else { return }
            self.reconnectNow()
        }
    }

    /// After the Mac wakes, a tunnel that failed while it slept shouldn't wait out its delay.
    private func reconnectAfterWake() {
        guard isEnabled, processHandle == nil, currentLoopbackPort != nil else { return }
        log.notice("Reconnecting Cloudflare Tunnel after wake")
        consecutiveRestarts = 0
        reconnectNow()
    }

    // MARK: Naming Helpers

    static func defaultTunnelName(computerName: String?) -> String {
        let slug = RemoteAccessServer.sanitizedHostname(computerName ?? "mac") ?? "mac"
        var name = "imcp-\(slug)"
        if name.count > 63 {
            name = String(name.prefix(63))
            while name.hasSuffix("-") { name.removeLast() }
        }
        return name
    }

    static func resolvedHostname(input: String, zoneName: String) -> String? {
        var cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("https://") {
            cleaned.removeFirst("https://".count)
        } else if cleaned.hasPrefix("http://") {
            cleaned.removeFirst("http://".count)
        }
        if let slash = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slash])
        }
        cleaned = FunnelPolicy.normalizedHost(cleaned)
        let zone = FunnelPolicy.normalizedHost(zoneName)
        guard !cleaned.isEmpty, !zone.isEmpty else { return nil }
        if cleaned == zone || cleaned.hasSuffix(".\(zone)") {
            return cleaned
        }
        return "\(cleaned).\(zone)"
    }

    var selectedZone: CloudflareZone? {
        zones.first(where: { $0.id == selectedZoneID }) ?? zones.first
    }

    // MARK: Startup & Discovery

    func refreshEnvironment() {
        isBinaryAvailable = processRunner.findBinary() != nil
        detectedCertURL = CloudflareAccount.discoverLocalCertAccount(searchURLs: certSearchURLs)?.url
    }

    private func restoreInitialState() {
        refreshEnvironment()
        if let saved = try? secretStorage.load() {
            account = saved
            state = .ready
            Task { [weak self] in
                await self?.refreshZones()
            }
        } else if let discovered = CloudflareAccount.discoverLocalCertAccount(searchURLs: certSearchURLs) {
            detectedCertURL = discovered.url
            account = discovered.account
            try? secretStorage.save(discovered.account)
            state = .ready
            Task { [weak self] in
                await self?.refreshZones()
            }
        } else {
            state = .off
        }
    }

    // MARK: Authentication

    /// Launches `cloudflared tunnel login` so the user can authorize a zone in their browser.
    func logInWithBrowser() async {
        refreshEnvironment()
        state = .loggingIn
        do {
            let newAccount = try await processRunner.runBrowserLogin(origincertURL: containerCertURL)
            try saveAndActivateAccount(newAccount)
            await refreshZones()
        } catch is CancellationError {
            state = account == nil ? .off : .ready
        } catch {
            log.error("Cloudflare browser login failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
        }
    }

    /// Imports credentials from a `cert.pem` file chosen by the user or detected on disk.
    func importCertPEM(from url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            let parsed = try CloudflareAccount.parseCertPEM(data: data)
            try saveAndActivateAccount(parsed)
            await refreshZones()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Imports the detected local `cert.pem` file if present.
    func useDetectedCert() async {
        refreshEnvironment()
        guard let detectedCertURL else {
            state = .failed("No cert.pem file was found.")
            return
        }
        await importCertPEM(from: detectedCertURL)
    }

    /// Authenticates with either pasted `cert.pem` text or a raw Cloudflare API Token.
    func logIn(credentialInput: String) async {
        let trimmed = credentialInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            state = .failed(CloudflareError.missingToken.localizedDescription)
            return
        }

        if trimmed.contains("-----BEGIN ") || trimmed.hasPrefix("{") {
            do {
                let parsed = try CloudflareAccount.parseCertPEM(trimmed)
                try saveAndActivateAccount(parsed)
                await refreshZones()
            } catch {
                state = .failed(error.localizedDescription)
            }
            return
        }

        // Try base64 cert.pem payload without headers first; fall back to raw API token.
        if let parsed = try? CloudflareAccount.parseCertPEM(trimmed) {
            do {
                try saveAndActivateAccount(parsed)
                await refreshZones()
            } catch {
                state = .failed(error.localizedDescription)
            }
            return
        }

        state = .discoveringZones
        let client = CloudflareAPIClient(apiToken: trimmed, transport: httpTransport)
        do {
            let discoveredZones = try await client.discoverZones()
            var accountID = discoveredZones.compactMap(\.account?.id).first
            if accountID == nil {
                accountID = try? await client.listAccounts().first?.id
            }
            guard let accountID, !accountID.isEmpty else {
                throw CloudflareError.missingAccountID
            }
            let newAccount = CloudflareAccount(
                accountID: accountID,
                zoneID: discoveredZones.first?.id,
                apiToken: trimmed
            )
            try saveAndActivateAccount(newAccount)
            applyDiscoveredZones(discoveredZones)
            state = .ready
        } catch {
            log.error("Cloudflare API token login failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
        }
    }

    /// Asks Cloudflare whether a pasted API token works. The token is only sent to Cloudflare.
    ///
    /// The verify call is for tokens that belong to a user. A token that belongs to an account is not
    /// known there, so a refusal is checked against the zone list before it counts as a failure.
    func checkAPIToken(_ token: String) async -> CloudflareTokenVerification {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .rejected(CloudflareError.missingToken.localizedDescription) }
        let client = CloudflareAPIClient(apiToken: trimmed, transport: httpTransport)
        do {
            let verdict = try await client.verifyToken()
            if case .rejected = verdict, (try? await client.listZones()) != nil {
                return .valid(expiresOn: nil)
            }
            return verdict
        } catch {
            return .rejected("iMCP+ could not reach Cloudflare: \(error.localizedDescription)")
        }
    }

    /// Signs in with a pasted API token through the same path as any other credential.
    func signIn(withAPIToken token: String) async {
        await logIn(credentialInput: token)
        if account != nil {
            defaults.set(true, forKey: DefaultsKey.signedInWithToken)
            isSignedInWithToken = true
        }
    }

    func refreshZones() async {
        guard let account else {
            zones = []
            state = .off
            return
        }
        let previousState = state
        if case .connected = previousState {
            // Keep connected status visible during a background zone refresh.
        } else {
            state = .discoveringZones
        }
        let client = CloudflareAPIClient(apiToken: account.apiToken, transport: httpTransport)
        do {
            let discovered = try await client.discoverZones(preferredZoneID: account.zoneID)
            applyDiscoveredZones(discovered)
            if case .connected = previousState {
                state = previousState
            } else {
                state = .ready
            }
            if isEnabled, let port = currentLoopbackPort, case .ready = state {
                await connect(localPort: port)
            }
        } catch {
            log.error("Cloudflare zone discovery failed: \(error.localizedDescription, privacy: .public)")
            if case .connected = previousState {
                state = previousState
            } else {
                state = .failed(error.localizedDescription)
                retryAfterFailure()
            }
        }
    }

    func logOut() {
        disconnect()
        try? secretStorage.clear()
        defaults.removeObject(forKey: DefaultsKey.hostname)
        defaults.removeObject(forKey: DefaultsKey.zoneID)
        defaults.removeObject(forKey: DefaultsKey.tunnelID)
        defaults.removeObject(forKey: DefaultsKey.tunnelName)
        defaults.removeObject(forKey: DefaultsKey.signedInWithToken)
        isSignedInWithToken = false
        account = nil
        zones = []
        selectedZoneID = ""
        configuredHostname = ""
        hostnameDraft = ""
        state = .off
    }

    // MARK: Tunnel Provisioning & Lifecycle

    /// Provisions the tunnel + DNS record for the drafted hostname and enables Cloudflare public access.
    func provisionAndConnect() async {
        guard account != nil else {
            state = .failed(CloudflareError.missingToken.localizedDescription)
            return
        }
        guard let zone = selectedZone else {
            state = .failed("Select a Cloudflare domain first.")
            return
        }
        guard let resolved = Self.resolvedHostname(input: hostnameDraft, zoneName: zone.name) else {
            state = .failed(CloudflareError.invalidHostname.localizedDescription)
            return
        }

        hostnameDraft = resolved
        let changed = configuredHostname != resolved || !isEnabled
        configuredHostname = resolved
        isEnabled = true

        if changed {
            onActiveHostnameChanged?(activeHostname)
        }
        if let port = currentLoopbackPort {
            await connect(localPort: port)
        } else {
            state = .provisioning
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            Task {
                await provisionAndConnect()
            }
        } else {
            disconnect()
        }
    }

    func disconnect() {
        generation += 1
        consecutiveRestarts = 0
        connectTask?.cancel()
        connectTask = nil
        stopProcess()
        let wasEnabled = isEnabled
        isEnabled = false
        if wasEnabled {
            onActiveHostnameChanged?(nil)
        }
        state = account == nil ? .off : .ready
    }

    /// Stops only the child `cloudflared` process without turning off the saved preference, e.g. on app quit.
    func stopRunningProcess() {
        generation += 1
        connectTask?.cancel()
        connectTask = nil
        stopProcess()
        currentLoopbackPort = nil
    }

    /// Called by `ServerController` when the shared `RemoteAccessServer` loopback listener changes state.
    func handleLoopbackPortChange(_ port: UInt16?) {
        currentLoopbackPort = port
        guard isEnabled else {
            stopProcess()
            return
        }
        guard let port else {
            generation += 1
            connectTask?.cancel()
            connectTask = nil
            stopProcess()
            state = account == nil ? .off : .ready
            return
        }
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            await self?.connect(localPort: port)
        }
    }

    func reportLoopbackFailure(_ message: String) {
        guard isEnabled else { return }
        stopProcess()
        state = .failed(message)
    }

    private func connect(localPort: UInt16) async {
        guard canRun, isEnabled, let account else { return }
        let zone = zoneForActiveHostname() ?? selectedZone
        guard let zone else {
            // Wait for zone discovery if it hasn't completed yet.
            if zones.isEmpty { return }
            state = .failed("Select a Cloudflare domain first.")
            return
        }

        let targetHost: String
        if let active = activeHostname {
            targetHost = active
        } else if let resolved = Self.resolvedHostname(input: hostnameDraft, zoneName: zone.name) {
            configuredHostname = resolved
            targetHost = resolved
        } else {
            state = .failed(CloudflareError.invalidHostname.localizedDescription)
            return
        }

        let accountID = zone.account?.id ?? account.accountID
        guard !accountID.isEmpty else {
            state = .failed(CloudflareError.missingAccountID.localizedDescription)
            return
        }

        generation += 1
        let current = generation
        stopProcess()
        state = .provisioning

        let client = CloudflareAPIClient(apiToken: account.apiToken, transport: httpTransport)
        do {
            let node = nodeHostname.flatMap { host in zoneContaining(host).map { (hostname: host, zoneID: $0.id) } }
            let provisioned = try await client.provisionTunnel(
                accountID: accountID,
                zoneID: zone.id,
                hostname: targetHost,
                tunnelName: defaultTunnelName,
                localPort: localPort,
                dnsClaim: nodeHostname == nil ? .createOnly : .skip,
                nodeHostname: node,
                ingressOnlyHostnames: legacyHostnames
            )
            guard current == generation, !Task.isCancelled, isEnabled else { return }

            defaults.set(provisioned.tunnelID, forKey: DefaultsKey.tunnelID)
            defaults.set(provisioned.tunnelName, forKey: DefaultsKey.tunnelName)

            let handle = try processRunner.startTunnel(runToken: provisioned.runToken) { [weak self] status, detail in
                Task { @MainActor [weak self] in
                    guard let self, current == self.generation, self.isEnabled else { return }
                    self.processHandle = nil
                    log.error(
                        "cloudflared exited with status \(status, privacy: .public): \(detail, privacy: .public)"
                    )
                    self.restartAfterExit(status: status, detail: detail, localPort: localPort, generation: current)
                }
            }
            processHandle = handle
            tunnelStartedAt = Date()
            let publicURL = FunnelPolicy.publicURL(host: provisioned.hostname)
            state = .connected(
                url: publicURL,
                tunnelName: provisioned.tunnelName,
                tunnelID: provisioned.tunnelID
            )
            log.notice("Cloudflare Tunnel connected at \(publicURL, privacy: .public)")
        } catch is CancellationError {
            return
        } catch {
            guard current == generation else { return }
            log.error("Cloudflare Tunnel provisioning failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
            retryAfterFailure()
        }
    }

    // MARK: Private Helpers

    private func saveAndActivateAccount(_ newAccount: CloudflareAccount) throws {
        try secretStorage.save(newAccount)
        account = newAccount
    }

    private func applyDiscoveredZones(_ discovered: [CloudflareZone]) {
        zones = discovered
        if selectedZoneID.isEmpty || !discovered.contains(where: { $0.id == selectedZoneID }) {
            if let preferred = account?.zoneID, discovered.contains(where: { $0.id == preferred }) {
                selectedZoneID = preferred
            } else if let first = discovered.first {
                selectedZoneID = first.id
            }
        }
        if hostnameDraft.isEmpty, let zone = selectedZone {
            hostnameDraft = "imcp.\(zone.name)"
            if configuredHostname.isEmpty {
                configuredHostname = hostnameDraft
            }
        }
    }

    private func updateDraftForSelectedZone(previousZoneID: String) {
        guard let newZone = zones.first(where: { $0.id == selectedZoneID }) else { return }
        if hostnameDraft.isEmpty {
            hostnameDraft = "imcp.\(newZone.name)"
            return
        }
        if let oldZone = zones.first(where: { $0.id == previousZoneID }),
            oldZone.id != newZone.id
        {
            let normalizedDraft = FunnelPolicy.normalizedHost(hostnameDraft)
            let oldSuffix = ".\(FunnelPolicy.normalizedHost(oldZone.name))"
            if normalizedDraft.hasSuffix(oldSuffix) {
                let prefix = String(normalizedDraft.dropLast(oldSuffix.count))
                hostnameDraft = "\(prefix).\(FunnelPolicy.normalizedHost(newZone.name))"
            } else if normalizedDraft == FunnelPolicy.normalizedHost(oldZone.name) {
                hostnameDraft = "imcp.\(FunnelPolicy.normalizedHost(newZone.name))"
            }
        }
    }

    private func zoneForActiveHostname() -> CloudflareZone? {
        let host = FunnelPolicy.normalizedHost(configuredHostname)
        if !host.isEmpty,
            let matched = zones.first(where: { zone in
                let zoneName = FunnelPolicy.normalizedHost(zone.name)
                return host == zoneName || host.hasSuffix(".\(zoneName)")
            })
        {
            return matched
        }
        return selectedZone
    }

    private func stopProcess() {
        processHandle?.terminate()
        processHandle = nil
    }

    /// Seconds to wait before each restart after `cloudflared` exits on its own.
    static let restartDelays: [Double] = [2, 5, 15, 30, 60]
    /// A tunnel that ran this long counts as healthy, so the next exit starts the delays over.
    static let stableSeconds: TimeInterval = 120

    /// Starts the tunnel again after `cloudflared` exited without being asked to,
    /// with growing delays that stop growing at the last one, and shows the failure only while it can't reconnect.
    private func restartAfterExit(status: Int32, detail: String, localPort: UInt16, generation current: Int) {
        if let started = tunnelStartedAt, Date().timeIntervalSince(started) >= Self.stableSeconds {
            consecutiveRestarts = 0
        }
        let attempt = consecutiveRestarts
        consecutiveRestarts += 1
        state = .failed(CloudflareError.processExited(status, detail).localizedDescription)
        // Keep trying: the last delay repeats until the tunnel stays up or someone turns it off.
        let delay = Self.restartDelays[min(attempt, Self.restartDelays.count - 1)]
        log.notice("Restarting Cloudflare Tunnel in \(delay, privacy: .public) seconds")
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.isEnabled, current == self.generation else { return }
            await self.connect(localPort: localPort)
        }
    }
}

#if DEBUG
    extension CloudflareTunnelController {
        /// Screenshots only: shows a state without touching Cloudflare or any real account.
        func debugShow(_ scenario: String) {
            switch scenario {
            case "connected":
                account = CloudflareAccount(accountID: "account", zoneID: "zone", apiToken: "not-a-real-token")
                zones = [
                    CloudflareZone(
                        id: "zone",
                        name: "example.com",
                        status: "active",
                        account: .init(id: "account", name: nil)
                    )
                ]
                selectedZoneID = "zone"
                hostnameDraft = "imcp.example.com"
                configuredHostname = "imcp.example.com"
                state = .connected(url: "https://imcp.example.com/mcp", tunnelName: "imcp-mac", tunnelID: "tunnel")
            case "missingdomain":
                // Signed in, but the account has no active domain.
                account = CloudflareAccount(accountID: "account", zoneID: nil, apiToken: "not-a-real-token")
                zones = []
                hostnameDraft = ""
                state = .ready
            default:
                account = nil
                zones = []
                state = .off
            }
        }
    }
#endif
