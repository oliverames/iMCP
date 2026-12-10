import CryptoKit
import Darwin
import Foundation

// Types that iMCP on iOS and on the Mac exchange.
// This file uses only Foundation and CryptoKit,
// so that app extensions can compile it.

/// A group of mobile tools that the user turns on separately.
enum MobileDomain: String, CaseIterable, Codable, Sendable {
    case health
    case alarms
    case device
    case contacts
    case location
    case calendar
    case reminders
    case home

    /// The Mac's synced preference key for whether this domain is on on the phone,
    /// such as `phoneDeviceEnabled`. The hosting Mac writes it when the phone's
    /// owner toggles the domain on the device, the hub syncs it between the
    /// Macs so every Mac's settings agree, and the Mac sends it back to the
    /// phone in its configuration — always after a fresh status read, so the
    /// phone's own toggle is never overwritten by a stale copy.
    var preferenceKey: String { "phone\(rawValue.capitalized)Enabled" }

    /// The synced key for when that toggle happened, such as
    /// `phoneDeviceEnabledAt`. The newest stamp wins wherever settings
    /// meet: a Mac never records an older toggle over a newer one, and the
    /// phone never applies a preference older than its own last toggle.
    var preferenceTimeKey: String { "phone\(rawValue.capitalized)EnabledAt" }

    /// Whether this domain's data exists only on the phone, so the Mac reaches
    /// it only through the phone: Health and Alarms have no Mac store, and
    /// Device is this phone's battery, Focus, and motion. These are the
    /// domains the iPhone app lists as shared with the Mac.
    ///
    /// The other domains (Contacts, Location, Calendar, Reminders, Home) are
    /// ones the Mac already reaches through its own data. The phone's copies
    /// are a fallback, there for an agent to reach into when the Macs can't
    /// answer, so their switches stay on the phone alone.
    var sharedWithMac: Bool {
        switch self {
        case .health, .alarms, .device: return true
        case .contacts, .location, .calendar, .reminders, .home: return false
        }
    }
}

/// The kinds of data that the phone sends to the Mac's cache.
enum MobileKind: String, Codable, CaseIterable, Sendable {
    case healthSample = "health.sample"
    case healthStatistic = "health.statistic"
    case workout = "health.workout"
    case clinicalRecord = "health.clinical"
    case alarm = "alarm"
    case deviceStatus = "device.status"
    case motionActivity = "device.motion"
    case deviceLocationFix = "device.location"
    /// The last location fix the phone reported, for `location_current` while it is away.
    case locationFix = "location.fix"

    var domain: MobileDomain {
        switch self {
        case .healthSample, .healthStatistic, .workout, .clinicalRecord: return .health
        case .alarm: return .alarms
        case .deviceStatus, .motionActivity, .deviceLocationFix: return .device
        case .locationFix: return .location
        }
    }
}

/// One object to store on the Mac, or the deletion of one.
///
/// `key` is what queries filter on:
/// the HealthKit type name or workout activity type.
/// `payload` is the JSON object that tools return, or nil for a deletion.
struct MobileRecord: Codable, Equatable, Sendable {
    var kind: MobileKind
    var id: String
    var key: String?
    var start: Date?
    var end: Date?
    var payload: Data?

    var isDeletion: Bool { payload == nil }

    static func deletion(kind: MobileKind, id: String) -> MobileRecord {
        MobileRecord(kind: kind, id: id, key: nil, start: nil, end: nil, payload: nil)
    }
}

/// Records that the phone has queued, in the order it queued them.
///
/// The Mac applies a batch in one transaction and then acknowledges `sequence`,
/// so the phone can drop the batch.
/// Applying a batch twice has the same result as applying it once.
struct MobileBatch: Codable, Equatable, Sendable {
    var sequence: Int64
    /// When the phone collected each domain's data, keyed by `MobileDomain` raw value.
    var syncedAt: [String: Date]
    var records: [MobileRecord]
    /// Kinds whose records this batch replaces in full, such as the alarm list.
    var replacing: [MobileKind] = []
    /// Whether the phone has more batches queued.
    var hasMore = false
}

/// JSON coding for messages between the phone and the Mac.
enum MobileCoding {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// Encodes a JSON object for a record payload, with ISO 8601 dates.
    static func payload<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format(date))
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// An ISO 8601 timestamp with milliseconds.
    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// MARK: - Link

/// Constants and messages for the connection between the phone and the Mac.
///
/// The Mac advertises a Bonjour service and listens with TLS that uses pre-shared keys.
/// The phone connects, proves that it holds a pairing secret or a device key,
/// and then serves MCP on the same connection,
/// so the Mac acts as the MCP client even though the phone dialed in.
enum MobileLink {
    static let serviceType = "_imcp-mobile._tcp"
    static let protocolVersion = 2
    static let defaultRemotePort: UInt16 = 4628
    static let defaultWebSocketPort: UInt16 = 4629
    static let mobileWebSocketPath = "/mobile"
    /// Tools that the Mac calls on the phone to move queued records.
    /// They aren't part of the tool list that MCP clients see.
    static let pullTool = "mobile_sync_pull"
    static let ackTool = "mobile_sync_ack"
    static let serverName = "iMCP iOS"

    static func pairingIdentity(_ pairingID: String) -> Data { Data("pair:\(pairingID)".utf8) }
    static func deviceIdentity(_ deviceID: String) -> Data { Data("device:\(deviceID)".utf8) }

    /// Normalizes a user-entered WebSocket endpoint URL for Tailscale Funnel or Cloudflare Tunnel.
    /// Accepts `wss://...`, `ws://...`, `https://...`, `http://...`, or a bare hostname,
    /// and ensures the path defaults to `/mobile` when empty or `/`.
    static func normalizedWebSocketURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "wss://\(trimmed)"
        }
        guard var components = URLComponents(string: candidate),
            let scheme = components.scheme?.lowercased(),
            let host = components.host, !host.isEmpty
        else { return nil }
        switch scheme {
        case "https": components.scheme = "wss"
        case "http":
            guard isLocalHost(host) else { return nil }
            components.scheme = "ws"
        case "wss": components.scheme = "wss"
        case "ws":
            guard isLocalHost(host) else { return nil }
            components.scheme = "ws"
        default: return nil
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = mobileWebSocketPath
        }
        return components.string
    }

    /// The TLS key for a pairing secret from the QR code.
    static func pairingKey(secret: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            info: Data("imcp-mobile-pairing-psk".utf8),
            outputByteCount: 32
        )
    }

    /// What a paired device's hello proves: the connection's role is part of it, so a captured
    /// hello can't be replayed in another role.
    static func helloPurpose(revoke: Bool, role: MobileRole?) -> String {
        if revoke { return "revoke" }
        return role == .client ? "connect:client" : "connect"
    }

    /// Proof that the sender holds `key`, bound to the device, the purpose,
    /// and `context`, such as the public keys of a pairing exchange.
    static func proof(key: SymmetricKey, device: String, purpose: String, context: Data = Data()) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: message(device, purpose, context), using: key)
        return Data(code).base64EncodedString()
    }

    static func verify(
        _ proof: String,
        key: SymmetricKey,
        device: String,
        purpose: String,
        context: Data = Data()
    ) -> Bool {
        guard let data = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            data,
            authenticating: message(device, purpose, context),
            using: key
        )
    }

    private static func message(_ device: String, _ purpose: String, _ context: Data) -> Data {
        Data("\(purpose)|\(device)|\(context.base64EncodedString())".utf8)
    }
}

/// The key exchange that gives a newly paired iPhone or iPad its device key.
///
/// Each side sends a one-time X25519 public key,
/// and both derive the device key from the shared secret, salted with the pairing key.
/// The device key never crosses the network,
/// so someone who saw the QR code and recorded the pairing can't learn it.
/// Each side's proof covers the public keys, so neither key can be swapped.
enum MobileKeyExchange {
    static func deviceKey(
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        peer: Data,
        pairingKey: SymmetricKey,
        device: String,
        phone: Data,
        mac: Data
    ) throws -> SymmetricKey {
        let shared = try privateKey.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        )
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: pairingKey.withUnsafeBytes { Data($0) },
            sharedInfo: Data("imcp-mobile-device-key|\(device)|".utf8) + phone + mac,
            outputByteCount: 32
        )
    }

    /// The Mac's proof that it holds the pairing key and chose `mac` for this phone.
    static func welcomeProof(
        pairingKey: SymmetricKey,
        pairingID: String,
        device: String,
        phone: Data,
        mac: Data
    ) -> String {
        MobileLink.proof(key: pairingKey, device: device, purpose: "welcome:\(pairingID)", context: phone + mac)
    }

    enum Role: Sendable {
        case phone
        case mac
    }

    /// Derives directional ChaCha20-Poly1305 session keys for app-layer encrypted WebSocket channels.
    static func sessionKeys(
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        peer: Data,
        psk: SymmetricKey,
        device: String,
        phone: Data,
        mac: Data,
        role: Role
    ) throws -> (send: SymmetricKey, receive: SymmetricKey) {
        let shared = try privateKey.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        )
        let salt = psk.withUnsafeBytes { Data($0) }
        let context = Data("imcp-mobile-ws-v1|\(device)|".utf8) + phone + mac
        let phoneToMac = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: context + Data("|c2s".utf8),
            outputByteCount: 32
        )
        let macToPhone = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: context + Data("|s2c".utf8),
            outputByteCount: 32
        )
        switch role {
        case .phone: return (phoneToMac, macToPhone)
        case .mac: return (macToPhone, phoneToMac)
        }
    }
}

/// How the iPhone or iPad connects to the Mac.
enum MobileTransportMode: String, Codable, CaseIterable, Sendable {
    case automatic
    case localOnly
    case tailscaleVPN
    case tailscaleFunnel
    case cloudflare

    var label: String {
        switch self {
        case .automatic: return "Automatic (Local Network, Tailscale, Cloudflare)"
        case .localOnly: return "Local Network (Bonjour)"
        case .tailscaleVPN: return "Tailscale VPN"
        case .tailscaleFunnel: return "Tailscale Funnel"
        case .cloudflare: return "Cloudflare Tunnel"
        }
    }

    var shortLabel: String {
        switch self {
        case .automatic: return "Automatic"
        // While the hub is the only way in (2026-12-07): "Home network" and "Internet".
        // Before: "Local Network", "Tailscale VPN", "Tailscale Funnel", "Cloudflare Tunnel".
        case .localOnly: return "Home network"
        case .tailscaleVPN: return "Tailscale VPN"
        case .tailscaleFunnel: return "Tailscale Funnel"
        case .cloudflare: return "Internet"
        }
    }
}

/// A concrete transport endpoint to dial.
enum MobileTransportCandidate: Equatable, Sendable {
    case bonjour(service: String)
    case tailscaleVPN(host: String, port: UInt16)
    case tailscaleFunnel(url: URL)
    case cloudflare(url: URL)

    var mode: MobileTransportMode {
        switch self {
        case .bonjour: return .localOnly
        case .tailscaleVPN: return .tailscaleVPN
        case .tailscaleFunnel: return .tailscaleFunnel
        case .cloudflare: return .cloudflare
        }
    }
}

extension MobileTransportMode {
    /// Returns the ordered list of endpoints to try for this mode.
    func candidates(
        service: String,
        tailnetHost: String?,
        tailnetPort: UInt16?,
        funnelURL: String?,
        cloudflareURL: String?
    ) -> [MobileTransportCandidate] {
        let trimmedHost = tailnetHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validHost = (trimmedHost?.isEmpty == false) ? trimmedHost : nil
        let effectivePort = (tailnetPort ?? 0) > 0 ? tailnetPort! : MobileLink.defaultRemotePort
        let parsedFunnel = MobileLink.normalizedWebSocketURL(funnelURL).flatMap(URL.init(string:))
        let parsedCloudflare = MobileLink.normalizedWebSocketURL(cloudflareURL).flatMap(URL.init(string:))

        switch self {
        case .localOnly:
            return [.bonjour(service: service)]
        case .tailscaleVPN:
            guard let validHost else { return [] }
            return [.tailscaleVPN(host: validHost, port: effectivePort)]
        case .tailscaleFunnel:
            guard let parsedFunnel else { return [] }
            return [.tailscaleFunnel(url: parsedFunnel)]
        case .cloudflare:
            guard let parsedCloudflare else { return [] }
            return [.cloudflare(url: parsedCloudflare)]
        case .automatic:
            // Nearby first, then Cloudflare, which works from any network and needs nothing on the phone,
            // then the Tailscale routes, which need Tailscale running on both devices.
            var list: [MobileTransportCandidate] = [.bonjour(service: service)]
            if let parsedCloudflare {
                list.append(.cloudflare(url: parsedCloudflare))
            }
            if let validHost {
                list.append(.tailscaleVPN(host: validHost, port: effectivePort))
            }
            if let parsedFunnel {
                list.append(.tailscaleFunnel(url: parsedFunnel))
            }
            return list
        }
    }

    func candidates(for code: MobilePairingCode) -> [MobileTransportCandidate] {
        candidates(
            service: code.service,
            tailnetHost: code.tailnetHost,
            tailnetPort: code.tailnetPort,
            funnelURL: code.funnelURL,
            cloudflareURL: code.cloudflareURL
        )
    }
}

/// The first message on a connection, from the phone.
/// Whether a connection's phone is the MCP server (the default, for sync) or the
/// MCP client (a paired phone calling the Mac's tools over the LAN).
enum MobileRole: String, Codable, Sendable {
    case server
    case client
}

/// The Mac's per-connection challenge, sent before the phone's hello.
/// The hello's proof covers it, so a captured hello (revoke included) can't be replayed later.
struct MobileNonce: Codable, Equatable, Sendable {
    var nonce: String

    /// A fresh random nonce, base64.
    static func fresh() -> MobileNonce {
        MobileNonce(nonce: Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) }).base64EncodedString())
    }

    var data: Data { Data(base64Encoded: nonce) ?? Data() }
}

struct MobileHello: Codable, Equatable, Sendable {
    var version: Int
    var device: String
    var name: String
    /// Present when pairing: the pairing ID from the QR code.
    var pairing: String?
    var proof: String
    /// Asks the Mac to forget this device, with a proof for the purpose `revoke`.
    var revoke: Bool?
    /// When pairing or over WebSocket: the phone's one-time X25519 public key, which `proof` covers.
    var exchange: Data?
    /// The phone's role on this connection. `nil` and `.server` are the sync role;
    /// `.client` asks the Mac to serve its tools to the phone.
    var role: MobileRole?
}

/// The Mac's reply. When pairing succeeds, it carries the Mac's half of the key exchange.
struct MobileWelcome: Codable, Equatable, Sendable {
    var ok: Bool
    var error: String? = nil
    var mac: String? = nil
    /// When pairing or over WebSocket: the Mac's one-time X25519 public key.
    var exchange: Data? = nil
    /// Proof that the Mac holds the pairing or device key, covering both public keys.
    var proof: String? = nil
    /// Optional remote endpoints advertised by the Mac.
    var tailnetHost: String? = nil
    var tailnetPort: UInt16? = nil
    var funnelURL: String? = nil
    var cloudflareURL: String? = nil
    /// The Mac's full configuration. A phone that has it ignores the individual endpoint fields above,
    /// which stay for phones from before configurations existed.
    var configuration: MobileConfiguration? = nil
}

/// What the QR code on the Mac carries.
struct MobilePairingCode: Equatable, Sendable {
    var service: String
    var pairingID: String
    var secret: Data
    var tailnetHost: String?
    var tailnetPort: UInt16?
    var funnelURL: String?
    var cloudflareURL: String?

    var url: URL {
        var components = URLComponents()
        components.scheme = "imcp"
        components.host = "pair"
        var items = [
            URLQueryItem(name: "v", value: String(MobileLink.protocolVersion)),
            URLQueryItem(name: "service", value: service),
            URLQueryItem(name: "id", value: pairingID),
            URLQueryItem(name: "secret", value: secret.base64URLEncodedString()),
        ]
        if let tailnetHost, !tailnetHost.isEmpty {
            items.append(URLQueryItem(name: "tailnet_host", value: tailnetHost))
        }
        if let tailnetPort, tailnetPort > 0 {
            items.append(URLQueryItem(name: "tailnet_port", value: String(tailnetPort)))
        }
        if let funnelURL, !funnelURL.isEmpty {
            items.append(URLQueryItem(name: "funnel_url", value: funnelURL))
        }
        if let cloudflareURL, !cloudflareURL.isEmpty {
            items.append(URLQueryItem(name: "cloudflare_url", value: cloudflareURL))
        }
        components.queryItems = items
        return components.url!
    }

    init(
        service: String,
        pairingID: String,
        secret: Data,
        tailnetHost: String? = nil,
        tailnetPort: UInt16? = nil,
        funnelURL: String? = nil,
        cloudflareURL: String? = nil
    ) {
        self.service = service
        self.pairingID = pairingID
        self.secret = secret
        self.tailnetHost = tailnetHost?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.tailnetPort = (tailnetPort ?? 0) > 0 ? tailnetPort : nil
        self.funnelURL = MobileLink.normalizedWebSocketURL(funnelURL)
        self.cloudflareURL = MobileLink.normalizedWebSocketURL(cloudflareURL)
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme == "imcp", components.host == "pair"
        else { return nil }
        let items = Dictionary(
            (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard items["v"] == String(MobileLink.protocolVersion),
            let service = items["service"], !service.isEmpty,
            let pairingID = items["id"], !pairingID.isEmpty,
            let secret = items["secret"].flatMap(Data.init(base64URLEncoded:)), secret.count >= 16
        else { return nil }
        let tailnetHost = items["tailnet_host"]
        let tailnetPort = items["tailnet_port"].flatMap(UInt16.init)
        let funnelURL = items["funnel_url"]
        let cloudflareURL = items["cloudflare_url"]
        self.init(
            service: service,
            pairingID: pairingID,
            secret: secret,
            tailnetHost: tailnetHost,
            tailnetPort: tailnetPort,
            funnelURL: funnelURL,
            cloudflareURL: cloudflareURL
        )
    }
}

/// What the phone shows before it dials the Mac that a pairing link or QR code names.
///
/// A link can name any server, so nothing is dialled and the saved pairing stays as it is
/// until the person confirms. When the phone is already paired, the review says which Mac
/// the new one replaces.
struct MobilePairingReview: Equatable, Sendable {
    var code: MobilePairingCode
    /// The Mac this phone is paired with now, or nil.
    var currentMac: String?

    var replacesPairing: Bool { currentMac != nil }

    /// The Mac's name as the link gives it. The link chooses it, so the addresses matter more.
    var macName: String { Self.displayName(ofService: code.service) }

    static func displayName(ofService service: String) -> String {
        for prefix in ["iMCP on ", "iMCP+ on "] where service.hasPrefix(prefix) {
            let name = String(service.dropFirst(prefix.count))
            if !name.isEmpty { return name }
        }
        return service
    }

    /// Every address the phone would dial, one per line.
    var addresses: [String] {
        var lines = ["Nearby (Bonjour): \(code.service)"]
        if let host = code.tailnetHost {
            lines.append("Tailscale: \(host):\(code.tailnetPort ?? MobileLink.defaultRemotePort)")
        }
        if let url = code.funnelURL { lines.append("Tailscale Funnel: \(url)") }
        if let url = code.cloudflareURL { lines.append("Cloudflare: \(url)") }
        return lines
    }

    var title: String { replacesPairing ? "Replace Your Mac?" : "Pair with \(macName)?" }

    var confirmTitle: String { replacesPairing ? "Replace" : "Pair" }

    var message: String {
        let warning = "Only continue if you opened this from iMCP+ on your own Mac."
        let summary: String
        if let currentMac {
            summary =
                "This device is paired with iMCP+ on \(currentMac). Pairing with \(macName) replaces it: health data, alarms and approval requests go to the new Mac instead."
        } else {
            summary = "This device will send its health data, alarms and approval requests to \(macName)."
        }
        return ([summary, warning, "Addresses:"] + addresses).joined(separator: "\n\n")
    }
}

extension MobileLink {
    /// Why `url` can't receive an access token, or nil when it can.
    ///
    /// The token is a bearer credential, so it travels over HTTPS. Plain HTTP is accepted only
    /// where the traffic stays on this device, the local network or the tailnet: loopback,
    /// `.local` names, and private, link-local or Tailscale IP literals.
    static func bearerEndpointProblem(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
            return "Enter a full https:// address."
        }
        switch scheme {
        case "https":
            return nil
        case "http":
            if isLocalHost(host) { return nil }
            return
                "Use https:// for this address. Plain http:// is only allowed for this device, .local names, and private or Tailscale IP addresses, because the access token would cross the internet unencrypted."
        default:
            return "Enter a full https:// address."
        }
    }

    /// Whether `host` is loopback, a `.local` name, or a private, link-local or Tailscale IP literal.
    static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        if host.hasSuffix(".local") { return true }
        if let octets = ipv4Octets(host) {
            let (a, b) = (octets[0], octets[1])
            return a == 127  // loopback
                || a == 10  // 10.0.0.0/8
                || (a == 172 && (16 ... 31).contains(b))  // 172.16.0.0/12
                || (a == 192 && b == 168)  // 192.168.0.0/16
                || (a == 169 && b == 254)  // link-local
                || (a == 100 && (64 ... 127).contains(b))  // Tailscale (100.64.0.0/10), encrypted by WireGuard
        }
        guard host.contains(":") else { return false }
        // IPv6: loopback (::1), unique local (fc00::/7, including Tailscale's fd7a:115c:a1e0::/48), link-local (fe80::/10).
        var addr = in6_addr()
        guard inet_pton(AF_INET6, host, &addr) == 1 else { return false }
        return withUnsafeBytes(of: addr) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count == 16 else { return false }
            // ::1 loopback
            if bytes[0 ..< 15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            // fc00::/7 unique local
            if (bytes[0] & 0xFE) == 0xFC { return true }
            // fe80::/10 link-local
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            return false
        }
    }

    private static func ipv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
                return nil
            }
            return Int(part).flatMap { $0 <= 255 ? $0 : nil }
        }
        return octets.count == 4 ? octets : nil
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
