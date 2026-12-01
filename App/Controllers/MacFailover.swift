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
/// Both Macs hold the same random key. A request names the sending Mac, the time and a random nonce,
/// and is refused when the time is more than `maximumSkew` away from now.
/// The receiving Mac remembers each nonce for as long as the request would still be fresh
/// (see ``PeerNonceCache``), so a copy of a signed request is refused instead of answered again.
enum FailoverPeerAuth {
    static let version = "imcp-peer-v2"
    static let timeHeader = "X-iMCP-Peer-Time"
    static let nodeHeader = "X-iMCP-Peer-Node"
    static let nonceHeader = "X-iMCP-Peer-Nonce"
    static let signatureHeader = "X-iMCP-Peer-Signature"
    static let maximumSkew: TimeInterval = 120

    static func requestMessage(method: String, path: String, time: Int, node: String, nonce: String) -> Data {
        Data("\(version)\n\(method.uppercased())\n\(path)\n\(time)\n\(node)\n\(nonce)".utf8)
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

    static func makeNonce() -> String {
        (0 ..< 16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// A nonce is 8 to 64 letters, digits, hyphens or underscores, so it can't carry anything else into the signature.
    static func isWellFormed(nonce: String) -> Bool {
        (8 ... 64).contains(nonce.utf8.count)
            && nonce.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7a) || $0 == 0x2d || $0 == 0x5f
            }
    }

    /// The headers for a signed request from `node`.
    static func requestHeaders(
        method: String,
        path: String,
        node: String,
        key: SymmetricKey,
        now: Date,
        nonce: String = makeNonce()
    ) -> [String: String] {
        let time = Int(now.timeIntervalSince1970)
        return [
            timeHeader: String(time),
            nodeHeader: node,
            nonceHeader: nonce,
            signatureHeader: sign(
                requestMessage(method: method, path: path, time: time, node: node, nonce: nonce),
                key: key
            ),
        ]
    }

    /// The sending Mac's name, the request's time and its nonce, if the request is signed with `key` and fresh.
    /// A request without a nonce, like one from a Mac on an older build, is refused.
    static func verifiedRequest(of message: HTTPRequestMessage, key: SymmetricKey, now: Date)
        -> (node: String, time: Int, nonce: String)?
    {
        guard let timeText = message.header(timeHeader), let time = Int(timeText), isFresh(time, now: now),
            let node = message.header(nodeHeader), !node.isEmpty,
            let signature = message.header(signatureHeader)
        else { return nil }
        guard let nonce = message.header(nonceHeader), isWellFormed(nonce: nonce) else {
            log.notice("A peer request had no usable nonce, so iMCP refused it. Both Macs need the same iMCP build.")
            return nil
        }
        let signed = requestMessage(method: message.method, path: message.path, time: time, node: node, nonce: nonce)
        return isValid(signature, for: signed, key: key) ? (node, time, nonce) : nil
    }

    /// The sending Mac's name, if the request is signed with `key` and fresh. It doesn't check for a replay.
    static func verifiedNode(of message: HTTPRequestMessage, key: SymmetricKey, now: Date) -> String? {
        verifiedRequest(of: message, key: key, now: now)?.node
    }
}

/// The nonces of recent signed requests, so that a copy of one isn't answered a second time.
///
/// A nonce is kept until its request could no longer pass the freshness check. Only requests with a good
/// signature are recorded, so a stranger can't fill the table. If it is full anyway, new requests are refused
/// instead of old nonces being forgotten.
struct PeerNonceCache {
    static let maximumEntries = 4096

    private var expiries: [String: Date] = [:]

    /// Records the nonce and returns `true`, or returns `false` if it was seen already or there's no room.
    mutating func admit(nonce: String, requestTime: Int, now: Date) -> Bool {
        expiries = expiries.filter { $0.value > now }
        guard expiries[nonce] == nil, expiries.count < Self.maximumEntries else { return false }
        let lastFresh = Date(timeIntervalSince1970: TimeInterval(requestTime) + FailoverPeerAuth.maximumSkew)
        expiries[nonce] = max(lastFresh, now).addingTimeInterval(1)
        return true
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
    private var nonces = PeerNonceCache()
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
        let received = now()
        guard config.role != .off, let key = config.key, !config.node.isEmpty, message.method == "GET",
            let request = FailoverPeerAuth.verifiedRequest(of: message, key: key, now: received),
            request.node != config.node,
            lock.withLock({ nonces.admit(nonce: request.nonce, requestTime: request.time, now: received) })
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
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): "The other Mac answered with HTTP \(code)."
            case .badSignature: "The other Mac's answer wasn't signed with the shared key."
            case .wrongNode(let node): "The address answered as \(node), not the other Mac."
            case .tooLarge: "The other Mac's answer was larger than iMCP reads."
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
    /// The most bytes of an answer that iMCP reads. A real snapshot is far smaller: ``OAuthAuthority/maximumPeerGrants``
    /// grants with every retired token hash come to about 2 MB.
    static let maximumResponseBytes = 4 * 1024 * 1024

    static func defaultTransport() -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        return { request in
            let (bytes, response) = try await session.bytes(for: request)
            if response.expectedContentLength > Int64(maximumResponseBytes) { throw PeerError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maximumResponseBytes { throw PeerError.tooLarge }
            }
            return (data, response)
        }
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
        guard data.count <= Self.maximumResponseBytes else { throw PeerError.tooLarge }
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

// MARK: - Recovery key

/// The shared key written out for a person to type on the other Mac.
///
/// A new key has 16 random bytes. With one check byte added, it's 28 Crockford base32 characters
/// (no I, L, O or U) in groups of four, such as `7GQ4-K2MX-…`. Reading forgives case, spaces and
/// dashes, and takes I and L as 1 and O as 0. The check byte catches a mistyped character.
enum FailoverRecoveryKey {
    static let keyLength = 16
    static let characterCount = 28
    static let groupLength = 4
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    enum Reading: Equatable {
        /// Fewer characters than a key has, so far.
        case incomplete(typed: Int)
        /// A character that isn't in a key, too many characters, or a failed check.
        case invalid
        case valid
    }

    static func generate() -> SymmetricKey { SymmetricKey(size: .bits128) }

    /// The typed form of a 16-byte key, or `nil` for a key of another length, such as a 32-byte bootstrap key.
    static func encode(_ key: SymmetricKey) -> String? {
        let bytes = key.withUnsafeBytes { Array($0) }
        guard bytes.count == keyLength else { return nil }
        var characters: [Character] = []
        var buffer = 0
        var bits = 0
        for byte in bytes + [checkByte(bytes)] {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                characters.append(alphabet[(buffer >> bits) & 31])
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { characters.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return stride(from: 0, to: characters.count, by: groupLength)
            .map { String(characters[$0 ..< min($0 + groupLength, characters.count)]) }
            .joined(separator: "-")
    }

    /// The key that `text` spells, if it's complete and passes the check.
    static func decode(_ text: String) -> SymmetricKey? {
        guard let values = values(in: text), values.count == characterCount else { return nil }
        var bytes: [UInt8] = []
        var buffer = 0
        var bits = 0
        for value in values {
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xFF))
            }
            buffer &= (1 << bits) - 1
        }
        // The last character's spare bits are always zero.
        guard buffer == 0, bytes.count == keyLength + 1 else { return nil }
        let key = Array(bytes.prefix(keyLength))
        guard bytes[keyLength] == checkByte(key) else { return nil }
        return SymmetricKey(data: Data(key))
    }

    static func read(_ text: String) -> Reading {
        guard let values = values(in: text) else { return .invalid }
        if values.count < characterCount { return .incomplete(typed: values.count) }
        return decode(text) == nil ? .invalid : .valid
    }

    /// Each character's value, skipping spaces and dashes, or `nil` if a character can't be in a key.
    private static func values(in text: String) -> [Int]? {
        var values: [Int] = []
        for character in text.uppercased() {
            if character == "-" || character.isWhitespace { continue }
            let mapped: Character =
                switch character {
                case "I", "L": "1"
                case "O": "0"
                default: character
                }
            guard let value = alphabet.firstIndex(of: mapped) else { return nil }
            values.append(value)
        }
        return values
    }

    private static func checkByte(_ bytes: [UInt8]) -> UInt8 {
        SHA256.hash(data: Data(bytes)).withUnsafeBytes { $0[0] }
    }
}

// MARK: - Setup

/// The choices in the Set Up Failover sheet, and the rules they must meet before iMCP applies them.
struct FailoverSetupDraft: Equatable {
    enum KeySource: Equatable {
        /// Keep the key this Mac already has.
        case keepCurrent
        /// Make a new key here and type it on the other Mac.
        case create
        /// Type the key that the other Mac showed.
        case enter
    }

    enum Problem: Equatable {
        case noRole
        case ownName
        case peerName
        case sameNames
        case domain
        case ownAddressIsShared
        case peerAddressIsShared
        case noCurrentKey
        case keyIncomplete
        case keyInvalid
    }

    var role: FailoverRole
    var ownNode: String
    var peerNode: String
    var domain: String
    var keySource: KeySource
    var enteredKey = ""

    /// The sheet's first state: what this Mac has now, with this Mac's name and the Cloudflare domain filled in.
    static func initial(
        role: FailoverRole,
        ownNode: String,
        peerNode: String,
        nodeDomain: String,
        sharedHostname: String,
        zoneNames: [String],
        hasKey: Bool
    ) -> FailoverSetupDraft {
        let role = role == .off ? FailoverRole.primary : role
        let domain =
            nodeDomain.isEmpty ? defaultDomain(sharedHostname: sharedHostname, zoneNames: zoneNames) : nodeDomain
        return FailoverSetupDraft(
            role: role,
            ownNode: ownNode,
            peerNode: peerNode,
            domain: domain,
            keySource: hasKey ? .keepCurrent : defaultKeySource(for: role)
        )
    }

    /// The Cloudflare domain that holds the shared hostname, such as `imcp.dev` for `imcp.dev` or `mcp.imcp.dev`.
    /// Each Mac's own address is one level below it, where Cloudflare's certificate covers it.
    static func defaultDomain(sharedHostname: String, zoneNames: [String]) -> String {
        let host = FunnelPolicy.normalizedHost(sharedHostname.trimmingCharacters(in: .whitespaces))
        guard !host.isEmpty else { return "" }
        let zone = zoneNames.map(FunnelPolicy.normalizedHost)
            .filter { host == $0 || host.hasSuffix(".\($0)") }
            .max { $0.count < $1.count }
        if let zone { return zone }
        let labels = host.split(separator: ".")
        return labels.count > 2 ? labels.dropFirst().joined(separator: ".") : host
    }

    /// The first Mac makes the key; the second types it.
    static func defaultKeySource(for role: FailoverRole) -> KeySource {
        role == .fallback ? .enter : .create
    }

    /// Changes the role. A key that this Mac already has stays; otherwise the key step follows the role.
    mutating func setRole(_ newRole: FailoverRole) {
        guard newRole != .off else { return }
        role = newRole
        if keySource != .keepCurrent { keySource = Self.defaultKeySource(for: newRole) }
    }

    var cleanOwnNode: String? { RemoteAccessServer.sanitizedHostname(ownNode) }
    var cleanPeerNode: String? { RemoteAccessServer.sanitizedHostname(peerNode) }

    var cleanDomain: String? {
        let domain = FunnelPolicy.normalizedHost(domain.trimmingCharacters(in: .whitespaces))
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
            labels.allSatisfy({ !$0.isEmpty && RemoteAccessServer.sanitizedHostname(String($0)) == String($0) })
        else { return nil }
        return domain
    }

    var ownAddress: String? { cleanOwnNode.flatMap { node in cleanDomain.map { "\(node).\($0)" } } }
    var peerAddress: String? { cleanPeerNode.flatMap { node in cleanDomain.map { "\(node).\($0)" } } }

    /// What's wrong with the role and names, in the order the sheet shows them.
    func nameProblems(sharedHostname: String) -> [Problem] {
        var problems: [Problem] = []
        if role == .off { problems.append(.noRole) }
        if cleanOwnNode == nil { problems.append(.ownName) }
        if cleanPeerNode == nil { problems.append(.peerName) }
        if let own = cleanOwnNode, own == cleanPeerNode { problems.append(.sameNames) }
        if cleanDomain == nil { problems.append(.domain) }
        let shared = FunnelPolicy.normalizedHost(sharedHostname)
        if !shared.isEmpty {
            if ownAddress == shared { problems.append(.ownAddressIsShared) }
            if peerAddress == shared { problems.append(.peerAddressIsShared) }
        }
        return problems
    }

    /// What's wrong with the key step, if anything.
    func keyProblem(hasCurrentKey: Bool) -> Problem? {
        switch keySource {
        case .keepCurrent:
            return hasCurrentKey ? nil : .noCurrentKey
        case .create:
            return nil
        case .enter:
            switch FailoverRecoveryKey.read(enteredKey) {
            case .valid: return nil
            case .incomplete: return .keyIncomplete
            case .invalid: return .keyInvalid
            }
        }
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
        didSet { defaults.set(peerNode, forKey: DefaultsKey.peerNode); if !isApplyingSetup { reconfigure() } }
    }
    @Published var ownNode: String {
        didSet { defaults.set(ownNode, forKey: DefaultsKey.ownNode); if !isApplyingSetup { reconfigure() } }
    }
    @Published var nodeDomain: String {
        didSet { defaults.set(nodeDomain, forKey: DefaultsKey.nodeDomain); if !isApplyingSetup { reconfigure() } }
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
    /// Set while the setup sheet's choices are applied, so the tunnel is provisioned once.
    private var isApplyingSetup = false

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

    /// Checks the peer and returns when the check is done, for the setup sheet.
    func check() async {
        await step()
    }

    /// The current key in the form the setup sheet shows, if it's a 16-byte key made by the sheet.
    var currentRecoveryKey: String? { key.flatMap(FailoverRecoveryKey.encode) }

    /// Applies the setup sheet's choices at once. A new key is saved first, so a Keychain failure changes nothing.
    func applySetup(
        role newRole: FailoverRole,
        ownNode: String,
        peerNode: String,
        nodeDomain: String,
        newKey: SymmetricKey?
    )
        throws
    {
        if let newKey {
            try FailoverKeyStore.save(newKey)
            key = newKey
            hasKey = true
        }
        isApplyingSetup = true
        self.ownNode = ownNode
        self.peerNode = peerNode
        self.nodeDomain = nodeDomain
        isApplyingSetup = false
        lastError = nil
        if newRole != role {
            role = newRole
            defaults.set(newRole.rawValue, forKey: DefaultsKey.role)
            policy = FailoverPolicy()
            isServingShared = newRole == .primary
        }
        reconfigure()
    }

    /// Points the shared hostname at this Mac now and says whether Cloudflare took the change. Primary only.
    func claimSharedHostname() async -> Bool {
        guard role == .primary else { return false }
        await assertShared()
        return isServingShared && lastError == nil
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
            let hosts = [tunnel.activeHostname].compactMap { $0 } + tunnel.activeAliasHostnames
            try oauth.mergePeerSnapshot(snapshot, publicResources: Set(hosts.map(FunnelPolicy.publicURL(host:))))
            lastGrantSync = Date()
        } catch {
            log.error("Sharing OAuth grants with the peer failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
