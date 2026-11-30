import Combine
import CryptoKit
import Foundation
import OSLog
import Security

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.mattt.iMCP", category: "failover")

/// What this Mac does when two Macs serve the same public Cloudflare hostname.
///
/// Each Mac has its own tunnel and its own address (`<node>.<domain>`), and both tunnels accept the
/// shared hostname. The primary always points the shared hostname's DNS record at its own tunnel.
/// The fallback watches the primary's own address and points the shared hostname at itself only
/// while the primary doesn't answer. Cloudflare applies a change to a proxied record at its edge
/// within seconds, so clients keep the same URL.
enum FailoverRole: String, CaseIterable, Identifiable, Sendable {
    case off
    case primary
    case fallback

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .primary: "Primary"
        case .fallback: "Fallback"
        }
    }
}

// MARK: - Signed peer requests

/// HMAC signatures for the requests and responses between the two Macs.
///
/// Both Macs hold the same random key. A request names the sending Mac and the time,
/// and is refused when the time is more than `maximumSkew` away from now.
/// The peer paths only read, so a replay within that window changes nothing.
enum FailoverPeerAuth {
    static let version = "imcp-peer-v1"
    static let timeHeader = "X-iMCP-Peer-Time"
    static let nodeHeader = "X-iMCP-Peer-Node"
    static let signatureHeader = "X-iMCP-Peer-Signature"
    static let maximumSkew: TimeInterval = 120

    static func requestMessage(method: String, path: String, time: Int, node: String) -> Data {
        Data("\(version)\n\(method.uppercased())\n\(path)\n\(time)\n\(node)".utf8)
    }

    static func responseMessage(path: String, time: Int, node: String, body: Data) -> Data {
        var data = Data("\(version)-response\n\(path)\n\(time)\n\(node)\n".utf8)
        data.append(contentsOf: SHA256.hash(data: body))
        return data
    }

    static func sign(_ message: Data, key: SymmetricKey) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: key)).base64EncodedString()
    }

    static func isValid(_ signature: String, for message: Data, key: SymmetricKey) -> Bool {
        guard let code = Data(base64Encoded: signature) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: message, using: key)
    }

    static func isFresh(_ time: Int, now: Date) -> Bool {
        abs(now.timeIntervalSince1970 - TimeInterval(time)) <= maximumSkew
    }

    /// The headers for a signed request from `node`.
    static func requestHeaders(method: String, path: String, node: String, key: SymmetricKey, now: Date)
        -> [String: String]
    {
        let time = Int(now.timeIntervalSince1970)
        return [
            timeHeader: String(time),
            nodeHeader: node,
            signatureHeader: sign(requestMessage(method: method, path: path, time: time, node: node), key: key),
        ]
    }

    /// The sending Mac's name, if the request is signed with `key` and fresh.
    static func verifiedNode(of message: HTTPRequestMessage, key: SymmetricKey, now: Date) -> String? {
        guard let timeText = message.header(timeHeader), let time = Int(timeText), isFresh(time, now: now),
            let node = message.header(nodeHeader), !node.isEmpty,
            let signature = message.header(signatureHeader)
        else { return nil }
        let signed = requestMessage(method: message.method, path: message.path, time: time, node: node)
        return isValid(signature, for: signed, key: key) ? node : nil
    }
}

// MARK: - Peer endpoint

/// What this Mac tells its peer about itself.
struct FailoverPeerStatus: Codable, Equatable, Sendable {
    var node: String
    var role: String
    /// Whether the shared hostname's DNS record points at this Mac's tunnel, as far as this Mac knows.
    var servingShared: Bool
    var version: Int = 1
}

/// Answers the peer Mac's signed requests on the public endpoint.
///
/// Every path answers `404` unless failover is on, a key is set, and the request is signed with it,
/// so the endpoint shows nothing to anyone else.
final class FailoverPeerService: @unchecked Sendable {
    static let shared = FailoverPeerService()

    static let pathPrefix = "/.well-known/imcp-peer/"
    static let statusPath = "/.well-known/imcp-peer/status"
    static let grantsPath = "/.well-known/imcp-peer/grants"

    struct Configuration {
        var key: SymmetricKey?
        var node: String
        var role: FailoverRole
        var servingShared: Bool
    }

    private let lock = NSLock()
    private var configuration = Configuration(key: nil, node: "", role: .off, servingShared: false)
    private let oauth: OAuthAuthority
    private let now: @Sendable () -> Date

    init(oauth: OAuthAuthority = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.oauth = oauth
        self.now = now
    }

    func update(_ configuration: Configuration) {
        lock.withLock { self.configuration = configuration }
    }

    static func handles(path: String) -> Bool { path.hasPrefix(pathPrefix) }

    func respond(to message: HTTPRequestMessage) -> ServedResponse {
        let config = lock.withLock { configuration }
        let notFound = ServedResponse.raw(status: 404, headers: [:], body: Data())
        guard config.role != .off, let key = config.key, !config.node.isEmpty, message.method == "GET",
            let peer = FailoverPeerAuth.verifiedNode(of: message, key: key, now: now()),
            peer != config.node
        else { return notFound }

        let body: Data
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        switch message.path {
        case Self.statusPath:
            let status = FailoverPeerStatus(
                node: config.node,
                role: config.role.rawValue,
                servingShared: config.servingShared
            )
            guard let data = try? encoder.encode(status) else { return notFound }
            body = data
        case Self.grantsPath:
            guard let data = try? encoder.encode(oauth.peerSnapshot()) else { return notFound }
            body = data
        default:
            return notFound
        }
        let time = Int(now().timeIntervalSince1970)
        let signature = FailoverPeerAuth.sign(
            FailoverPeerAuth.responseMessage(path: message.path, time: time, node: config.node, body: body),
            key: key
        )
        return .raw(
            status: 200,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
                FailoverPeerAuth.timeHeader: String(time),
                FailoverPeerAuth.nodeHeader: config.node,
                FailoverPeerAuth.signatureHeader: signature,
            ],
            body: body
        )
    }
}

// MARK: - Peer client

/// Makes signed requests to the peer Mac's own address and checks the signed answers.
struct FailoverPeerClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum PeerError: LocalizedError, Equatable {
        case badStatus(Int)
        case badSignature
        case wrongNode(String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): "The other Mac answered with HTTP \(code)."
            case .badSignature: "The other Mac's answer wasn't signed with the shared key."
            case .wrongNode(let node): "The address answered as \(node), not the other Mac."
            }
        }
    }

    var key: SymmetricKey
    var ownNode: String
    var peerNode: String
    var peerHost: String
    var transport: Transport
    var now: @Sendable () -> Date = { Date() }

    static let timeout: TimeInterval = 6

    static func defaultTransport() -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        return { try await session.data(for: $0) }
    }

    func get(_ path: String) async throws -> Data {
        guard let url = URL(string: "https://\(peerHost)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "GET"
        for (name, value) in FailoverPeerAuth.requestHeaders(
            method: "GET",
            path: path,
            node: ownNode,
            key: key,
            now: now()
        ) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw PeerError.badStatus(http.statusCode) }
        guard let timeText = http.value(forHTTPHeaderField: FailoverPeerAuth.timeHeader), let time = Int(timeText),
            FailoverPeerAuth.isFresh(time, now: now()),
            let node = http.value(forHTTPHeaderField: FailoverPeerAuth.nodeHeader),
            let signature = http.value(forHTTPHeaderField: FailoverPeerAuth.signatureHeader),
            FailoverPeerAuth.isValid(
                signature,
                for: FailoverPeerAuth.responseMessage(path: path, time: time, node: node, body: data),
                key: key
            )
        else { throw PeerError.badSignature }
        guard node == peerNode else { throw PeerError.wrongNode(node) }
        return data
    }

    func status() async throws -> FailoverPeerStatus {
        try Self.decoder.decode(FailoverPeerStatus.self, from: await get(FailoverPeerService.statusPath))
    }

    func grants() async throws -> OAuthPeerSnapshot {
        try Self.decoder.decode(OAuthPeerSnapshot.self, from: await get(FailoverPeerService.grantsPath))
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

// MARK: - Shared key

/// The key that both Macs sign with, kept in the Keychain.
enum FailoverKeyStore {
    private static var query: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).failover",
            kSecAttrAccount: "peer-key",
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    /// A key needs at least 16 bytes; the generated ones have 32.
    static func key(fromBase64 text: String) -> SymmetricKey? {
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            data.count >= 16
        else { return nil }
        return SymmetricKey(data: data)
    }

    static func load() -> SymmetricKey? {
        var request = query
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
            data.count >= 16
        else { return nil }
        return SymmetricKey(data: data)
    }

    static func save(_ key: SymmetricKey) throws {
        let data = key.withUnsafeBytes { Data($0) }
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query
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

    static func clear() {
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Decisions

/// The pure failover rules, kept apart from timers and the network so that tests can drive them.
struct FailoverPolicy: Equatable, Sendable {
    /// Checks in a row that the primary must miss before the fallback takes the shared hostname.
    static let failuresBeforeTakeover = 3
    /// Checks in a row that the primary must answer, serving the shared hostname, before the fallback lets go.
    static let successesBeforeRelease = 2

    var consecutiveFailures = 0
    var consecutiveSuccesses = 0

    enum Action: Equatable {
        case none
        /// Point the shared hostname at this Mac.
        case claim
        /// Stop pointing the shared hostname at this Mac (the primary has it again).
        case release
    }

    /// Records one check of the peer and says what the fallback should do.
    mutating func fallbackStep(peer: FailoverPeerStatus?, isServingShared: Bool) -> Action {
        if let peer {
            consecutiveFailures = 0
            consecutiveSuccesses += 1
            if isServingShared, peer.servingShared, consecutiveSuccesses >= Self.successesBeforeRelease {
                return .release
            }
            return .none
        }
        consecutiveSuccesses = 0
        consecutiveFailures += 1
        if consecutiveFailures >= Self.failuresBeforeTakeover {
            // Keep asserting while the primary stays away, in case a claim failed or was undone.
            return .claim
        }
        return .none
    }
}

// MARK: - Controller

/// Runs failover on this Mac: checks the peer, moves the shared hostname, and shares OAuth grants.
@MainActor
final class FailoverController: ObservableObject {
    enum PeerState: Equatable {
        case unknown
        case reachable(FailoverPeerStatus, at: Date)
        case unreachable(failures: Int, since: Date, reason: String)
    }

    enum DefaultsKey {
        static let role = "failoverRole"
        static let peerNode = "failoverPeerNode"
        static let ownNode = "failoverOwnNode"
        static let nodeDomain = "failoverNodeDomain"
    }

    static let checkInterval: Duration = .seconds(15)
    /// Grants are shared every this many checks (about once a minute).
    static let grantSyncEvery = 4
    /// The primary re-asserts the shared hostname every this many checks.
    static let assertEvery = 4

    @Published private(set) var role: FailoverRole
    @Published var peerNode: String {
        didSet { defaults.set(peerNode, forKey: DefaultsKey.peerNode); reconfigure() }
    }
    @Published var ownNode: String {
        didSet { defaults.set(ownNode, forKey: DefaultsKey.ownNode); reconfigure() }
    }
    @Published var nodeDomain: String {
        didSet { defaults.set(nodeDomain, forKey: DefaultsKey.nodeDomain); reconfigure() }
    }
    @Published private(set) var peerState: PeerState = .unknown
    @Published private(set) var isServingShared = false
    @Published private(set) var hasKey: Bool
    @Published private(set) var lastGrantSync: Date?
    @Published private(set) var lastError: String?

    private let defaults: UserDefaults
    private let tunnel: CloudflareTunnelController
    private let peerService: FailoverPeerService
    private let oauth: OAuthAuthority
    private let transport: FailoverPeerClient.Transport
    private var key: SymmetricKey?
    private var policy = FailoverPolicy()
    private var loop: Task<Void, Never>?
    private var tick = 0

    init(
        tunnel: CloudflareTunnelController,
        defaults: UserDefaults = .standard,
        peerService: FailoverPeerService = .shared,
        oauth: OAuthAuthority = .shared,
        transport: @escaping FailoverPeerClient.Transport = FailoverPeerClient.defaultTransport(),
        computerName: String? = Host.current().localizedName
    ) {
        self.tunnel = tunnel
        self.defaults = defaults
        self.peerService = peerService
        self.oauth = oauth
        self.transport = transport

        if defaults === UserDefaults.standard {
            DevBootstrap.seedFailoverIfNeeded(defaults: defaults, computerName: computerName) { secret in
                if FailoverKeyStore.load() == nil, let key = FailoverKeyStore.key(fromBase64: secret) {
                    try? FailoverKeyStore.save(key)
                }
            }
        }
        let storedKey = defaults === UserDefaults.standard ? FailoverKeyStore.load() : nil
        self.key = storedKey
        self.hasKey = storedKey != nil
        self.role = FailoverRole(rawValue: defaults.string(forKey: DefaultsKey.role) ?? "") ?? .off
        self.peerNode = defaults.string(forKey: DefaultsKey.peerNode) ?? ""
        self.ownNode =
            defaults.string(forKey: DefaultsKey.ownNode)
            ?? RemoteAccessServer.sanitizedHostname(computerName ?? "mac") ?? "mac"
        self.nodeDomain = defaults.string(forKey: DefaultsKey.nodeDomain) ?? ""
        reconfigure()
    }

    /// This Mac's own public address, such as `macbook-pro.imcp.dev`.
    var ownHost: String? { Self.host(node: ownNode, domain: nodeDomain) }
    /// The other Mac's own public address.
    var peerHost: String? { Self.host(node: peerNode, domain: nodeDomain) }

    static func host(node: String, domain: String) -> String? {
        let node = RemoteAccessServer.sanitizedHostname(node) ?? ""
        let domain = FunnelPolicy.normalizedHost(domain)
        guard !node.isEmpty, !domain.isEmpty else { return nil }
        return "\(node).\(domain)"
    }

    /// Whether failover has everything it needs to run.
    var isReady: Bool { role != .off && key != nil && ownHost != nil && peerHost != nil }

    func setRole(_ newRole: FailoverRole) {
        guard newRole != role else { return }
        role = newRole
        defaults.set(newRole.rawValue, forKey: DefaultsKey.role)
        policy = FailoverPolicy()
        isServingShared = newRole == .primary
        reconfigure()
    }

    /// Saves a shared key pasted in Settings (base64, at least 16 bytes).
    func setKey(base64 text: String) -> Bool {
        guard let newKey = FailoverKeyStore.key(fromBase64: text) else { return false }
        do {
            try FailoverKeyStore.save(newKey)
        } catch {
            lastError = "Couldn't save the shared key: \(error.localizedDescription)"
            return false
        }
        key = newKey
        hasKey = true
        reconfigure()
        return true
    }

    /// Checks the peer now instead of waiting for the next check.
    func checkNow() {
        Task { await self.step() }
    }

    // MARK: Wiring

    private func reconfigure() {
        let active = isReady
        if role == .primary { isServingShared = true }
        tunnel.configureFailover(
            nodeHostname: role == .off ? nil : ownHost,
            sharedPolicy: Self.sharedPolicy(role: role, active: active, servingShared: isServingShared)
        )
        publishPeerConfiguration()
        loop?.cancel()
        loop = nil
        guard active else {
            peerState = .unknown
            return
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.step()
                try? await Task.sleep(for: Self.checkInterval)
            }
        }
    }

    static func sharedPolicy(role: FailoverRole, active: Bool, servingShared: Bool)
        -> CloudflareTunnelController.SharedHostnamePolicy
    {
        // Without a peer to watch, the primary still serves the address and the fallback still stands by.
        guard active else {
            switch role {
            case .off: return .exclusive
            case .primary: return .claim
            case .fallback: return .serveOnly
            }
        }
        switch role {
        case .off: return .exclusive
        case .primary: return .claim
        case .fallback: return servingShared ? .claim : .serveOnly
        }
    }

    private func publishPeerConfiguration() {
        peerService.update(
            .init(
                key: key,
                node: RemoteAccessServer.sanitizedHostname(ownNode) ?? "",
                role: role,
                servingShared: isServingShared
            )
        )
    }

    private func step() async {
        guard isReady, let key, let peerHost,
            let own = RemoteAccessServer.sanitizedHostname(ownNode),
            let peer = RemoteAccessServer.sanitizedHostname(peerNode)
        else { return }
        tick += 1
        let client = FailoverPeerClient(
            key: key,
            ownNode: own,
            peerNode: peer,
            peerHost: peerHost,
            transport: transport
        )

        var status: FailoverPeerStatus?
        do {
            status = try await client.status()
            peerState = .reachable(status!, at: Date())
        } catch {
            let since: Date
            if case .unreachable(_, let earlier, _) = peerState { since = earlier } else { since = Date() }
            peerState = .unreachable(
                failures: policy.consecutiveFailures + 1,
                since: since,
                reason: error.localizedDescription
            )
            log.notice(
                "Peer \(peerHost, privacy: .public) didn't answer: \(error.localizedDescription, privacy: .public)"
            )
        }

        switch role {
        case .off:
            return
        case .primary:
            if status != nil { policy.consecutiveFailures = 0 }
            if tick % Self.assertEvery == 1 {
                await assertShared()
            }
        case .fallback:
            switch policy.fallbackStep(peer: status, isServingShared: isServingShared) {
            case .none:
                break
            case .claim:
                if !isServingShared {
                    log.notice("Primary \(peerHost, privacy: .public) is unreachable, taking the shared hostname")
                    isServingShared = true
                    tunnel.configureFailover(nodeHostname: ownHost, sharedPolicy: .claim)
                    await assertShared()
                } else if policy.consecutiveFailures % Self.assertEvery == 0 {
                    await assertShared()
                }
            case .release:
                log.notice("Primary \(peerHost, privacy: .public) is back and serving, releasing the shared hostname")
                isServingShared = false
                tunnel.configureFailover(nodeHostname: ownHost, sharedPolicy: .serveOnly)
                publishPeerConfiguration()
            }
        }

        if status != nil, tick % Self.grantSyncEvery == 1 {
            await syncGrants(client)
        }
    }

    private func assertShared() async {
        let ok = await tunnel.assertSharedHostname()
        if role == .primary { isServingShared = ok }
        lastError = ok ? nil : tunnel.lastSharedHostnameError
        publishPeerConfiguration()
    }

    private func syncGrants(_ client: FailoverPeerClient) async {
        do {
            let snapshot = try await client.grants()
            try oauth.mergePeerSnapshot(snapshot)
            lastGrantSync = Date()
        } catch {
            log.error("Sharing OAuth grants with the peer failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
