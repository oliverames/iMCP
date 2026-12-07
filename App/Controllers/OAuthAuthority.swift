import CryptoKit
import Foundation
import OSLog
import Security

private let log = Logger.server

/// An app that asks to use iMCP: a client registered through RFC 7591,
/// or one that a Client ID Metadata Document describes.
struct OAuthClient: Equatable, Sendable {
    var id: String
    /// The name that the client chose, after ``ClientName/sanitized(_:)``.
    var name: String
    /// The only URIs that the client can be sent back to.
    var redirectURIs: [String]
}

/// An error in the form that OAuth endpoints report it.
struct OAuthError: Error, Equatable, Sendable {
    var code: String
    var description: String
    /// The HTTP status of a token endpoint response.
    var status = 400

    static func invalidRequest(_ description: String) -> Self {
        .init(code: "invalid_request", description: description)
    }
    static func invalidGrant(_ description: String) -> Self { .init(code: "invalid_grant", description: description) }
    static func invalidClient(_ description: String) -> Self { .init(code: "invalid_client", description: description) }
    static func invalidTarget(_ description: String) -> Self { .init(code: "invalid_target", description: description) }
    static func invalidScope(_ description: String) -> Self { .init(code: "invalid_scope", description: description) }
    static let unavailable = OAuthError(
        code: "server_error",
        description: "iMCP couldn't save or read its grants. Try again.",
        status: 503
    )
}

struct OAuthTokens: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresIn: Int
    /// What the grant allows, in the form that the token response reports.
    var scope: String = OAuthScope.base
}

/// The scopes that iMCP's authorization server understands.
///
/// `mcp` is the original scope and asks for full access, as `mcp:write` does. `mcp:read` alone asks for
/// read-only access. A scope never widens what the owner approves: the owner can always narrow a request,
/// and a read-only request can't be approved as full access.
enum OAuthScope {
    static let base = "mcp"
    static let read = "mcp:read"
    static let write = "mcp:write"
    /// In the order that metadata lists them.
    static let supported = [base, read, write]
    /// What a token response reports for a full grant.
    static let full = "mcp mcp:write"

    /// The scopes in a space-separated `scope` parameter. Nothing, or only blanks, means `mcp`.
    /// A scope that iMCP doesn't know is refused, so a client can't believe it got something that it didn't.
    static func parse(_ value: String?) throws -> Set<String> {
        let names = (value ?? "").split(whereSeparator: { $0 == " " }).map(String.init)
        guard !names.isEmpty else { return [base] }
        if let unknown = names.first(where: { !supported.contains($0) }) {
            throw OAuthError.invalidScope("The scope \"\(unknown)\" isn't supported. Use mcp, mcp:read, or mcp:write.")
        }
        return Set(names)
    }

    /// The scopes, spelled once each in the order of ``supported``.
    static func normalized(_ scopes: Set<String>) -> String {
        supported.filter(scopes.contains).joined(separator: " ")
    }

    /// Whether the scopes ask for read-only access: `mcp:read` and nothing that implies more.
    static func isReadOnly(_ scopes: Set<String>) -> Bool { scopes == [read] }

    /// The scope that a grant reports to its client.
    static func granted(readOnly: Bool) -> String { readOnly ? read : full }
}

/// What the owner decided about an authorization request.
enum OAuthDecision: Equatable, Sendable {
    /// `readOnly` limits the grant to tools that don't change anything.
    case approved(readOnly: Bool)
    case denied
}

/// What iMCP shows the owner when an app asks for access.
struct OAuthApprovalRequest: Equatable, Sendable {
    var id: String
    var clientName: String
    /// The host that the app's authorization response goes to.
    var redirectHost: String
    /// Whether the app's client ID is a URL that the app controls, rather than one that iMCP issued.
    var usesMetadataDocument: Bool
    /// Whether the redirect goes to this Mac, so that any app on the Mac could receive it.
    var redirectsToThisMac: Bool
    /// The client ID, in full, because the name is whatever the app chose.
    var clientID: String = ""
    /// The redirect URI, in full, that the approval goes back to.
    var redirectURI: String = ""
    /// A short code that the browser that started the request shows. The owner confirms that it matches.
    var verificationCode: String = ""
    /// The sender's address where it's known, or `""`. A denial applies to this sender and app together.
    var remote: String = ""
    /// Whether the redirect URI uses an app's own scheme, which any app on the device could claim.
    var redirectsToCustomScheme: Bool = false
    /// Whether the app registered itself through `/register` and the owner has never approved a grant for it.
    /// Anyone can register with any name, so a prompt for such an app is the one a phishing page would cause.
    var isNewSelfRegisteredApp: Bool = false
    /// The scopes that the app asked for, normalized (see ``OAuthScope``). No `scope` parameter means `mcp`.
    var requestedScope: String = OAuthScope.base

    var requestedScopes: Set<String> { Set(requestedScope.split(separator: " ").map(String.init)) }

    /// Whether the app asked for read-only access, and nothing more. The owner can't widen that request.
    var requestsReadOnlyOnly: Bool { OAuthScope.isReadOnly(requestedScopes) }

    /// Where the dialog's access choice starts.
    ///
    /// `mcp` asks for full access, as `mcp:write` does, but most apps send only `mcp` (claude.ai does),
    /// so starting every such request on read-only left owners with read-only grants they never chose.
    /// The choice starts on full access for a request that asked for `mcp:write`, or that comes from a
    /// well-known product (judged by its redirect, see ``knownApp``). Other apps start on read-only.
    var defaultReadOnly: Bool {
        if requestsReadOnlyOnly { return true }
        return !(requestedScopes.contains(OAuthScope.write) || knownApp != nil)
    }

    /// Whether the owner may approve full access: not when the app asked for read-only.
    var canGrantFullAccess: Bool { !requestsReadOnlyOnly }

    /// What the approval window and the iPhone prompt say about ``isNewSelfRegisteredApp``.
    static let newSelfRegisteredAppWarning =
        "New app that registered itself. Approve only if you just started connecting it."

    /// The well-known product that this request comes from, judged by where the approval goes back to.
    /// The app's name is whatever it chose, but only that product's own site can receive the response.
    var knownApp: KnownOAuthApp? { KnownOAuthApp.match(redirectURI: redirectURI, clientName: clientName) }

    /// The warnings that the approval window shows, most important first.
    ///
    /// A well-known redirect host drops the "registered itself" warning: it's the real signal,
    /// and sites such as claude.ai register a new client every time.
    var warnings: [String] {
        var result: [String] = []
        if redirectsToThisMac {
            result.append(
                "This address is on this Mac, so any app on it can receive the approval. Only allow an app that you started."
            )
        }
        if redirectsToCustomScheme {
            result.append(
                "This address belongs to an app on a device, and any app there can claim it. Only allow an app that you started."
            )
        }
        if isNewSelfRegisteredApp && knownApp == nil {
            result.append(Self.newSelfRegisteredAppWarning)
        }
        return result
    }

    /// The address to show for where the approval goes: the host for a well-known product, the full URI otherwise.
    var displayedRedirect: String { knownApp != nil ? redirectHost : redirectURI }

    /// What the approval window asks the owner, here so the iPhone approval can ask the same.
    var confirmationPrompt: String {
        "Allow only if your browser is waiting on iMCP and shows the code \(ConfirmationCode.grouped(verificationCode))."
    }
}

/// A product that iMCP recognizes by the site its approval goes back to.
struct KnownOAuthApp: Equatable, Sendable {
    /// The name to show.
    var name: String
    /// The Settings entry with this product's logo, or nil for a product that has none yet.
    var client: KnownClient?
    /// The symbol to show when there's no logo.
    var symbol: String

    /// The hosts whose own callbacks identify a product. Exact matches only, over https.
    private static let claudeHosts: Set<String> = ["claude.ai", "claude.com"]
    private static let chatGPTHosts: Set<String> = [
        "chatgpt.com", "chat.openai.com", "openai.com", "platform.openai.com",
    ]

    static func match(redirectURI: String, clientName: String) -> KnownOAuthApp? {
        guard let components = URLComponents(string: redirectURI),
            components.scheme?.lowercased() == "https",
            components.user == nil, components.password == nil,
            let host = components.host?.lowercased()
        else { return nil }
        if claudeHosts.contains(host) {
            // Claude Duet connects through claude.ai too, and says so in its name.
            let client: KnownClient = KnownClient.match(name: clientName) == .claudeDuet ? .claudeDuet : .claudeAI
            return KnownOAuthApp(
                name: client == .claudeDuet ? "Claude Duet" : "Claude",
                client: client,
                symbol: client.symbol
            )
        }
        if chatGPTHosts.contains(host) {
            return KnownOAuthApp(name: "ChatGPT", client: nil, symbol: "bubble.left.fill")
        }
        return nil
    }
}

/// iMCP's own OAuth 2.1 authorization server for public access,
/// following the MCP authorization spec, version 2025-11-25.
///
/// Authorization codes and access tokens live in memory only:
/// codes last a minute, access tokens an hour, and a restart ends both.
/// Grants and their refresh tokens' hashes are saved in the Keychain, so access lasts until revoked.
/// Every secret is random and stored as a SHA-256 digest.
final class OAuthAuthority: @unchecked Sendable {
    static let shared = OAuthAuthority()

    static let accessTokenLifetime: TimeInterval = 3600
    static let codeLifetime: TimeInterval = 60
    /// How long iMCP remembers a used code, to end the grant if the code comes back.
    static let usedCodeMemory: TimeInterval = 600
    static let pendingLifetime: TimeInterval = 130
    static let maximumPending = 16
    /// The most requests that wait at once for one sender, or for one app where the sender's address is not known.
    static let maximumPendingPerRemote = 3
    /// How long iMCP answers `access_denied` without asking, after the owner denies an app or lets a request expire.
    static let denialCooldown: TimeInterval = 120
    static let maximumRegisteredClients = 100
    /// The most grants that iMCP reads from a peer Mac's snapshot. Each client may hold a grant for each
    /// public address, so this is far more than a real snapshot holds.
    static let maximumPeerGrants = 500
    /// Retired refresh tokens that each grant remembers. A presented one ends the grant, and two Macs that share
    /// grants use them to tell which copy is further along; 64 covers days of hourly refreshes on one Mac.
    static let maximumRetiredRefreshTokens = 64
    /// How long after a refresh token rotates that iMCP accepts the token it replaced, once, in case the
    /// response with the new token got lost. After that, or a second time, the old token ends the grant.
    static let refreshGraceWindow: TimeInterval = 60
    /// How long after a request uses a grant that iMCP saves the new `lastUsedAt`. Requests that arrive in the
    /// meantime share that one save, so heavy use doesn't write to the Keychain on every request.
    static let lastUsedSaveDelay: TimeInterval = 60
    static let accessPrefix = "imcpat_"
    static let refreshPrefix = "imcprt_"
    static let clientPrefix = "imcpc_"
    static let scope = "mcp"

    typealias MetadataFetch = @Sendable (URL) async throws -> Data

    private struct Code {
        var client: OAuthClient
        var redirectURI: String
        var challenge: String
        var resource: String
        var readOnly: Bool
        var redirectHost: String
        var expires: Date
    }

    private struct AccessEntry {
        var grantID: UUID
        var resource: String
        var expires: Date
    }

    private struct Pending {
        var request: OAuthApprovalRequest
        var client: OAuthClient
        var redirectURI: String
        var state: String?
        var challenge: String
        var resource: String
        var expires: Date
        var decision: OAuthDecision?
        /// The hash of the secret that the starting browser's cookie holds.
        var pollSecretHash: Data
        /// The sender's address, or `""` where it isn't known.
        var remote: String

        var throttleKey: String { OAuthAuthority.throttleKey(clientID: client.id, remote: remote) }
    }

    /// The result of starting an authorization request.
    enum PendingStart: Equatable {
        /// The request waits for the owner. `superseded` lists earlier requests from the same app and sender
        /// that this one replaced, whose approval prompts should close.
        case started(OAuthApprovalRequest, superseded: [String])
        /// The owner recently denied this app, so iMCP answers `access_denied` without asking.
        case coolingDown
        /// Too many requests wait.
        case full
    }

    /// What `/authorize` does next with a pending request.
    enum PendingOutcome: Equatable {
        case unknown
        case waiting
        case denied(redirectURI: String, state: String?, clientID: String)
        case approved(redirectURI: String, state: String?, code: String)
    }

    private let storage: any OAuthGrantStorage
    private let fetchMetadata: MetadataFetch
    private let now: @Sendable () -> Date
    /// How long a refresh token lasts without being used, or `nil` for no limit.
    /// Each refresh issues a new token, so a client that keeps using its grant never reaches it.
    private let refreshLifetime: TimeInterval?
    private let refreshGrace: TimeInterval
    private let lastUsedSaveDelay: TimeInterval
    private let lock = NSLock()
    /// Whether a grant's `lastUsedAt` changed in memory since the last save, and a save is scheduled for it.
    private var lastUsedSavePending = false

    private var grants: [OAuthGrant] = []
    /// Grants that ended, so that a peer Mac's copy doesn't bring them back.
    /// Grants have no lifetime, so neither do tombstones; each is a UUID and a date.
    private var tombstones: [UUID: Date] = [:]
    /// Whether the saved tombstones couldn't be read. Merging a peer's grants then stops (fails closed).
    private var tombstonesUnreadable = false
    private var loadError: (any Error)?
    /// Grants whose revocation iMCP couldn't save. They stay unusable until a save succeeds.
    private var suspended: Set<UUID> = []
    /// The clients that registered themselves. They are saved beside the grants, so a restart keeps them.
    private var registered: [String: (client: OAuthClient, at: Date)] = [:]
    /// Whether the saved clients couldn't be read. Saving then waits for a read to work, so it can't overwrite them.
    private var clientsUnreadable = false
    private var metadataClients: [String: (client: OAuthClient, expires: Date)] = [:]
    private var pending: [String: Pending] = [:]
    private var pollSecrets: [String: String] = [:]
    private var codes: [Data: Code] = [:]
    private var usedCodes: [Data: (grantID: UUID, expires: Date)] = [:]
    private var accessTokens: [Data: AccessEntry] = [:]
    private var changeHandler: (@Sendable () -> Void)?
    private var tokenFailures = FailedAuthLimiter()
    private var registrations = KeyedAuthLimiter(maximumFailures: 20, window: 60, blockDuration: 60)
    private var authorizations = KeyedAuthLimiter(maximumFailures: 10, window: 60, blockDuration: 60)
    /// When iMCP may ask the owner again about an app and sender that the owner denied.
    private var denials: [String: Date] = [:]

    init(
        storage: any OAuthGrantStorage = KeychainOAuthGrantStorage(),
        fetchMetadata: @escaping MetadataFetch = { try await ClientMetadataFetcher.fetch($0) },
        now: @escaping @Sendable () -> Date = { Date() },
        refreshLifetime: TimeInterval? = nil,
        refreshGrace: TimeInterval = OAuthAuthority.refreshGraceWindow,
        lastUsedSaveDelay: TimeInterval = OAuthAuthority.lastUsedSaveDelay
    ) {
        self.storage = storage
        self.fetchMetadata = fetchMetadata
        self.now = now
        self.refreshLifetime = refreshLifetime
        self.refreshGrace = refreshGrace
        self.lastUsedSaveDelay = lastUsedSaveDelay
        lock.withLock { _ = try? loadIfNeeded(force: true) }
    }

    /// Sets a function that runs after the list of grants changes, such as for Settings to refresh.
    func setChangeHandler(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { changeHandler = handler }
    }

    private func notifyChange() {
        lock.withLock { changeHandler }?()
    }

    // MARK: Pure rules

    static func hash(_ secret: String) -> Data {
        Data(SHA256.hash(data: Data(secret.utf8)))
    }

    static func makeSecret(prefix: String) -> String {
        prefix + AccessToken.makeSecret().dropFirst(AccessToken.secretPrefix.count)
    }

    /// Whether `verifier` produces `challenge` under PKCE's S256 method.
    static func verifyPKCE(verifier: String, challenge: String) -> Bool {
        guard isValidVerifier(verifier), isValidChallenge(challenge) else { return false }
        let digest = Data(SHA256.hash(data: Data(verifier.utf8)))
        let computed = Data(base64URL(digest).utf8)
        let expected = Data(challenge.utf8)
        // Compare every byte, so that the time doesn't show how much matched.
        guard computed.count == expected.count else { return false }
        return zip(computed, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// RFC 7636: 43 to 128 characters from the unreserved set.
    static func isValidVerifier(_ value: String) -> Bool {
        (43 ... 128).contains(value.utf8.count)
            && value.utf8.allSatisfy { byte in
                (0x30 ... 0x39).contains(byte) || (0x41 ... 0x5A).contains(byte) || (0x61 ... 0x7A).contains(byte)
                    || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            }
    }

    /// An S256 challenge is a SHA-256 digest in Base64URL without padding: 43 characters.
    static func isValidChallenge(_ value: String) -> Bool {
        value.utf8.count == 43
            && value.utf8.allSatisfy { byte in
                (0x30 ... 0x39).contains(byte) || (0x41 ... 0x5A).contains(byte) || (0x61 ... 0x7A).contains(byte)
                    || byte == 0x2D || byte == 0x5F
            }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Whether a client may register this redirect URI:
    /// HTTPS, HTTP to this Mac's loopback address for apps that run on it, or the reverse-DNS scheme of a
    /// native app, such as `com.example.app:/callback` (RFC 8252 section 7.1).
    /// It can't carry a fragment or a user name, because those make the destination unclear.
    static func isAllowedRedirectURI(_ value: String) -> Bool {
        guard value.utf8.count <= 512, let components = URLComponents(string: value),
            let scheme = components.scheme?.lowercased(),
            components.fragment == nil, components.user == nil, components.password == nil
        else { return false }
        switch scheme {
        case "https": return !(components.host ?? "").isEmpty
        case "http": return components.host.map { isLoopbackHost($0) } ?? false
        default: return isPrivateUseScheme(scheme)
        }
    }

    /// A scheme that an app registers for itself: lowercase letters, digits, `-` and `.`, with at least one dot
    /// between non-empty parts, so that it names a domain the app's developer controls (`com.example.app`).
    /// A plain word such as `file` or `data` is never accepted.
    static func isPrivateUseScheme(_ scheme: String) -> Bool {
        let parts = scheme.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2
            && parts.allSatisfy { part in
                !part.isEmpty && part.first != "-" && part.last != "-"
                    && part.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
            }
            && parts[0].first.map { $0.isLetter } == true
    }

    /// What the owner sees as the place the approval returns to: the host, or for an app's own scheme, the scheme.
    static func redirectDisplayHost(_ uri: String) -> String {
        guard let components = URLComponents(string: uri) else { return "" }
        if let host = components.host?.lowercased(), !host.isEmpty { return host }
        return components.scheme.map { "\($0.lowercased()):" } ?? ""
    }

    static func usesCustomScheme(_ uri: String) -> Bool {
        guard let scheme = URLComponents(string: uri)?.scheme?.lowercased() else { return false }
        return scheme != "https" && scheme != "http"
    }

    /// Whether `presented` is a redirect URI that a client registered as `registered`.
    ///
    /// The match is exact, with one exception from RFC 8252 section 7.3: for an `http` URI on a loopback address,
    /// the port may differ, because a native app listens on whatever port is free when it starts.
    /// The scheme, the host (`localhost`, `127.0.0.1` or `[::1]`, not one for another), the path and the query
    /// must still match exactly. The authorization code stays tied to the URI that was presented.
    static func redirectURI(_ presented: String, matches registered: String) -> Bool {
        if presented == registered { return true }
        guard isAllowedRedirectURI(presented), isAllowedRedirectURI(registered),
            let one = URLComponents(string: presented), let two = URLComponents(string: registered),
            one.scheme?.lowercased() == "http", two.scheme?.lowercased() == "http",
            let oneHost = one.host?.lowercased(), let twoHost = two.host?.lowercased(),
            isLoopbackHost(oneHost), loopbackName(oneHost) == loopbackName(twoHost),
            one.port.map({ (1 ... 65535).contains($0) }) ?? true,
            two.port.map({ (1 ... 65535).contains($0) }) ?? true,
            one.percentEncodedPath == two.percentEncodedPath, one.percentEncodedQuery == two.percentEncodedQuery
        else { return false }
        return true
    }

    private static func loopbackName(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
    }

    /// The URI of this server's MCP endpoint, if `presented` names it.
    /// Accepts the endpoint's own URI and the bare origin that RFC 8707 also allows,
    /// with a lowercase or uppercase scheme and host.
    static func canonicalResource(_ presented: String?, host: String) -> String? {
        let canonical = FunnelPolicy.publicURL(host: host)
        guard let presented else { return canonical }
        guard let components = URLComponents(string: presented), components.scheme?.lowercased() == "https",
            components.host?.lowercased() == host, components.port == nil || components.port == 443,
            components.query == nil, components.fragment == nil, components.user == nil
        else { return nil }
        return ["", "/", "/mcp"].contains(components.path) ? canonical : nil
    }

    // MARK: Limits

    /// The seconds until failed token requests may try again, or `nil` if they may now.
    func tokenRetryAfter() -> Int? {
        lock.withLock { tokenFailures.retryAfter(now: now()) }
    }

    func recordTokenFailure() {
        lock.withLock { tokenFailures.recordFailure(now: now()) }
    }

    /// Counts a registration from `remote` and returns the seconds to wait if it made too many.
    /// Each sender has its own count, so one sender's traffic doesn't block the others.
    func admitRegistration(remote: String = "") -> Int? {
        lock.withLock { registrations.admit(key: remote, now: now()) }
    }

    /// Counts a new authorization request from `remote` and returns the seconds to wait if it made too many.
    func admitAuthorization(remote: String = "") -> Int? {
        lock.withLock { authorizations.admit(key: remote, now: now()) }
    }

    // MARK: Clients

    /// Registers a client for RFC 7591 dynamic registration.
    func register(name: String?, redirectURIs: [String]) throws -> OAuthClient {
        guard !redirectURIs.isEmpty, redirectURIs.count <= 5, redirectURIs.allSatisfy(Self.isAllowedRedirectURI) else {
            throw OAuthError(
                code: "invalid_redirect_uri",
                description:
                    "Use up to 5 HTTPS redirect URIs, HTTP URIs on localhost, 127.0.0.1, or [::1], or a reverse-DNS app scheme such as com.example.app:/callback."
            )
        }
        let client = OAuthClient(
            id: Self.makeSecret(prefix: Self.clientPrefix),
            name: ClientName.sanitized(name ?? ""),
            redirectURIs: redirectURIs
        )
        try lock.withLock {
            if registered.count >= Self.maximumRegisteredClients {
                // A client with a grant stays: its owner would have to connect again. Only registrations
                // that no grant uses can go, oldest first.
                _ = try? loadIfNeeded()
                let connected = Set(grants.map(\.clientID))
                guard
                    let oldest = registered.filter({ !connected.contains($0.key) })
                        .min(by: { $0.value.at < $1.value.at })
                else {
                    throw OAuthError(
                        code: "temporarily_unavailable",
                        description: "Too many apps are connected. Try again later.",
                        status: 503
                    )
                }
                registered.removeValue(forKey: oldest.key)
            }
            registered[client.id] = (client, now())
            saveClients()
        }
        return client
    }

    /// Whether the owner has approved a grant for this client that is still in force.
    func hasApprovedGrant(clientID: String) -> Bool {
        lock.withLock { grants.contains { $0.clientID == clientID } }
    }

    /// The client with this ID, fetching its metadata document if the ID is an HTTPS URL.
    func resolveClient(id: String) async -> OAuthClient? {
        if let known = lock.withLock({ registered[id]?.client }) { return known }
        guard let url = Self.metadataURL(for: id) else { return nil }
        let cached: OAuthClient? = lock.withLock {
            guard let entry = metadataClients[id], entry.expires > now() else { return nil }
            return entry.client
        }
        if let cached { return cached }
        guard let data = try? await fetchMetadata(url), let client = Self.parseMetadataDocument(data, url: id) else {
            return nil
        }
        lock.withLock {
            if metadataClients.count >= Self.maximumRegisteredClients { metadataClients.removeAll() }
            metadataClients[id] = (client, now().addingTimeInterval(3600))
        }
        return client
    }

    /// The URL in a Client ID Metadata Document client ID: HTTPS with a path, and nothing else.
    static func metadataURL(for clientID: String) -> URL? {
        guard clientID.hasPrefix("https://"), clientID.utf8.count <= 512, let url = URL(string: clientID),
            let components = URLComponents(string: clientID), components.fragment == nil, components.query == nil,
            components.user == nil, components.password == nil, components.port == nil,
            components.path.count > 1, url.host() != nil
        else { return nil }
        return url
    }

    /// Reads a Client ID Metadata Document, which must name its own URL as its client ID.
    static func parseMetadataDocument(_ data: Data, url: String) -> OAuthClient? {
        guard data.count <= 16 * 1024,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["client_id"] as? String == url,
            let uris = object["redirect_uris"] as? [String], !uris.isEmpty, uris.count <= 5,
            uris.allSatisfy(isAllowedRedirectURI)
        else { return nil }
        // iMCP issues no client secrets, so a document can't ask for authentication.
        if let method = object["token_endpoint_auth_method"] as? String, method != "none" { return nil }
        let name = (object["client_name"] as? String).map(ClientName.sanitized)
        let fallback = URL(string: url)?.host() ?? ClientName.unnamed
        return OAuthClient(id: url, name: name ?? fallback, redirectURIs: uris)
    }

    // MARK: Authorization requests

    /// Records a request that waits for the owner's decision.
    /// Returns its ID, or `nil` if too many wait.
    func beginPending(
        client: OAuthClient,
        redirectURI: String,
        state: String?,
        challenge: String,
        resource: String,
        scope: String = OAuthScope.base
    ) -> OAuthApprovalRequest? {
        guard
            case .started(let request, _) = startPending(
                client: client,
                redirectURI: redirectURI,
                state: state,
                challenge: challenge,
                resource: resource,
                scope: scope
            )
        else { return nil }
        return request
    }

    /// Starts a request that waits for the owner's decision, unless the owner just denied this app,
    /// or too many requests wait. An earlier undecided request from the same app and sender is replaced,
    /// so one app shows the owner one prompt at a time.
    func startPending(
        client: OAuthClient,
        redirectURI: String,
        state: String?,
        challenge: String,
        resource: String,
        scope: String = OAuthScope.base,
        remote: String = ""
    ) -> PendingStart {
        let host = Self.redirectDisplayHost(redirectURI)
        let throttleKey = Self.throttleKey(clientID: client.id, remote: remote)
        return lock.withLock {
            let time = now()
            pending = pending.filter { $0.value.expires > time }
            pollSecrets = pollSecrets.filter { pending[$0.key] != nil }
            denials = denials.filter { $0.value > time }
            // With no sender address (Funnel, or a header that can't be trusted), every sender shares
            // one key, so the key is the app: it holds one waiting request and one denial cooldown,
            // and a flood that reuses one client_id can't stack up prompts. Where the sender is known,
            // the key is the app and sender together.
            if denials[throttleKey] != nil { return .coolingDown }
            let superseded = Array(
                pending.filter { $0.value.decision == nil && $0.value.throttleKey == throttleKey }.keys
            )
            for id in superseded {
                pending.removeValue(forKey: id)
                pollSecrets.removeValue(forKey: id)
            }
            guard pending.count < Self.maximumPending else { return .full }
            let held =
                remote.isEmpty
                ? pending.values.count(where: { $0.throttleKey == throttleKey })
                : pending.values.count(where: { $0.remote == remote })
            if held >= Self.maximumPendingPerRemote { return .full }
            let request = OAuthApprovalRequest(
                id: Self.makeSecret(prefix: "imcpa_"),
                clientName: client.name,
                redirectHost: host,
                usesMetadataDocument: client.id.hasPrefix("https://"),
                redirectsToThisMac: Self.isLoopbackHost(host),
                clientID: client.id,
                redirectURI: redirectURI,
                verificationCode: Self.makeVerificationCode(),
                remote: remote,
                redirectsToCustomScheme: Self.usesCustomScheme(redirectURI),
                isNewSelfRegisteredApp: client.id.hasPrefix(Self.clientPrefix)
                    && !grants.contains { $0.clientID == client.id },
                requestedScope: scope
            )
            let secret = Self.makeSecret(prefix: "")
            pollSecrets[request.id] = secret
            pending[request.id] = Pending(
                request: request,
                client: client,
                redirectURI: redirectURI,
                state: state,
                challenge: challenge,
                resource: resource,
                expires: time.addingTimeInterval(Self.pendingLifetime),
                pollSecretHash: Self.hash(secret),
                remote: remote
            )
            return .started(request, superseded: superseded)
        }
    }

    /// What a denial or a limit is kept against: the app, and the sender where its address is known.
    static func throttleKey(clientID: String, remote: String) -> String { "\(clientID)|\(remote)" }

    func setDecision(_ decision: OAuthDecision, for id: String) {
        lock.withLock {
            guard let entry = pending[id] else { return }
            var decision = decision
            // An app that asked for read-only access gets nothing more, whatever answers for the owner.
            if case .approved = decision, entry.request.requestsReadOnlyOnly { decision = .approved(readOnly: true) }
            pending[id]?.decision = decision
            if decision == .denied, let entry = pending[id] {
                // Don't ask again about this app for a while, so that it can't keep prompting the owner.
                denials[Self.throttleKey(clientID: entry.client.id, remote: entry.remote)] =
                    now().addingTimeInterval(Self.denialCooldown)
            }
        }
    }

    /// Where a pending request stands.
    /// An approval issues the authorization code and ends the request.
    /// Only a poll that presents the pending request's secret, from the cookie that
    /// `/authorize` set in the starting browser, can learn the outcome, or get the code.
    func outcome(ofPending id: String, pollSecret: String?) -> PendingOutcome {
        lock.withLock {
            guard let entry = pending[id], let pollSecret, Self.hash(pollSecret) == entry.pollSecretHash else {
                return .unknown
            }
            let time = now()
            guard entry.expires > time else {
                pending.removeValue(forKey: id)
                return .denied(redirectURI: entry.redirectURI, state: entry.state, clientID: entry.client.id)
            }
            switch entry.decision {
            case nil:
                return .waiting
            case .denied:
                pending.removeValue(forKey: id)
                return .denied(redirectURI: entry.redirectURI, state: entry.state, clientID: entry.client.id)
            case .approved(let readOnly):
                pending.removeValue(forKey: id)
                let code = Self.makeSecret(prefix: "imcpx_")
                codes = codes.filter { $0.value.expires > time }
                codes[Self.hash(code)] = Code(
                    client: entry.client,
                    redirectURI: entry.redirectURI,
                    challenge: entry.challenge,
                    resource: entry.resource,
                    readOnly: readOnly,
                    redirectHost: entry.request.redirectHost,
                    expires: time.addingTimeInterval(Self.codeLifetime)
                )
                return .approved(redirectURI: entry.redirectURI, state: entry.state, code: code)
            }
        }
    }

    /// The request to show the owner for a pending ID, for a poll that presents its secret.
    func approvalRequest(forPending id: String, pollSecret: String?) -> OAuthApprovalRequest? {
        lock.withLock {
            guard let entry = pending[id], let pollSecret, Self.hash(pollSecret) == entry.pollSecretHash else {
                return nil
            }
            return entry.request
        }
    }

    /// The secret that `/authorize` puts in the starting browser's cookie. It's handed out once,
    /// when the request begins, and only its hash stays.
    func takePollSecret(forPending id: String) -> String? {
        lock.withLock { pollSecrets.removeValue(forKey: id) }
    }

    /// Six random digits, the same kind of code that local pairing shows. Fork-only.
    static func makeVerificationCode() -> String {
        ConfirmationCode.random()
    }

    // MARK: Tokens

    /// Trades an authorization code for tokens, once.
    func exchange(
        code: String,
        clientID: String,
        redirectURI: String,
        verifier: String,
        resource: String?,
        host: String
    ) throws -> OAuthTokens {
        defer { notifyChange() }
        return try lock.withLock {
            let time = now()
            let digest = Self.hash(code)
            usedCodes = usedCodes.filter { $0.value.expires > time }
            guard let entry = codes.removeValue(forKey: digest) else {
                // A code that comes back may be stolen, so end the grant that it created.
                if let used = usedCodes[digest] {
                    try? revokeLocked(used.grantID)
                    log.notice("An authorization code was used twice, so iMCP revoked its grant")
                }
                throw OAuthError.invalidGrant("The authorization code isn't valid.")
            }
            guard entry.expires > time else { throw OAuthError.invalidGrant("The authorization code expired.") }
            guard entry.client.id == clientID, entry.redirectURI == redirectURI else {
                throw OAuthError.invalidGrant("The code was issued for another client or redirect URI.")
            }
            guard Self.verifyPKCE(verifier: verifier, challenge: entry.challenge) else {
                throw OAuthError.invalidGrant("The code verifier doesn't match.")
            }
            if let resource {
                guard Self.canonicalResource(resource, host: host) == entry.resource else {
                    throw OAuthError.invalidTarget("The code was issued for another resource.")
                }
            }
            try loadIfNeeded()

            let refresh = Self.makeSecret(prefix: Self.refreshPrefix)
            let grant = OAuthGrant(
                id: UUID(),
                clientID: entry.client.id,
                clientName: entry.client.name,
                redirectHost: entry.redirectHost,
                resource: entry.resource,
                permissions: entry.readOnly ? .readOnly : .allTools,
                createdAt: time,
                refreshHash: Self.hash(refresh),
                scope: OAuthScope.granted(readOnly: entry.readOnly)
            )
            // An app that connects again replaces its earlier grant for the same endpoint.
            let replaced = grants.filter { $0.clientID == grant.clientID && $0.resource == grant.resource }
            var changed = grants.filter { old in !replaced.contains { $0.id == old.id } }
            changed.append(grant)
            try save(changed)
            for old in replaced { dropAccessTokens(for: old.id) }
            if !replaced.isEmpty { recordTombstones(replaced.map(\.id), at: time) }
            usedCodes[digest] = (grant.id, time.addingTimeInterval(Self.usedCodeMemory))
            return OAuthTokens(
                accessToken: issueAccessToken(for: grant, at: time),
                refreshToken: refresh,
                expiresIn: Int(Self.accessTokenLifetime),
                scope: grant.scope ?? Self.scope
            )
        }
    }

    /// Trades a refresh token for new tokens. The old refresh token stops working.
    /// A refresh token that rotation already replaced ends the grant, except once, shortly after it was replaced:
    /// the client may never have received the response with the new token, so iMCP accepts the previous token
    /// one time within ``refreshGraceWindow``. That rotation retires the new token too, so neither can be used again.
    /// A grant whose refresh token wasn't used for longer than the authority's refresh lifetime ends.
    ///
    /// A refresh keeps the scope that the grant has. `scope`, if given, can ask for less, and the grant narrows to it
    /// for good (a full grant refreshed with `mcp:read` becomes read-only). Asking for more than the grant has fails
    /// with `invalid_scope`, before the refresh token rotates.
    func refresh(
        refreshToken: String,
        clientID: String,
        resource: String?,
        host: String,
        scope: String? = nil
    ) throws -> OAuthTokens {
        defer { notifyChange() }
        return try lock.withLock {
            let time = now()
            let digest = Self.hash(refreshToken)
            try loadIfNeeded()
            var viaGrace = false
            var found = grants.firstIndex(where: { $0.refreshHash == digest })
            if found == nil, let index = grants.firstIndex(where: { $0.retiredRefreshHashes.last == digest }),
                grants[index].graceRotatedAt == nil, let rotatedAt = grants[index].rotatedAt,
                (0 ... refreshGrace).contains(time.timeIntervalSince(rotatedAt))
            {
                found = index
                viaGrace = true
            }
            guard let index = found else {
                if let reused = grants.first(where: { $0.retiredRefreshHashes.contains(digest) }) {
                    try? revokeLocked(reused.id)
                    log.notice("A retired refresh token came back, so iMCP revoked its grant")
                }
                throw OAuthError.invalidGrant("The refresh token isn't valid.")
            }
            let grant = grants[index]
            guard !suspended.contains(grant.id), grant.clientID == clientID else {
                throw OAuthError.invalidGrant("The refresh token isn't valid.")
            }
            if let refreshLifetime, time.timeIntervalSince(grant.rotatedAt ?? grant.createdAt) > refreshLifetime {
                try? revokeLocked(grant.id)
                log.notice("A refresh token expired unused, so iMCP ended its grant")
                throw OAuthError.invalidGrant("The refresh token expired.")
            }
            if let resource, Self.canonicalResource(resource, host: host) != grant.resource {
                throw OAuthError.invalidTarget("The grant is for another resource.")
            }

            let asked = scope.map { !$0.split(separator: " ").isEmpty } ?? false
            let requested = try OAuthScope.parse(scope)
            let narrowsToReadOnly = asked && OAuthScope.isReadOnly(requested)
            // A grant that the owner narrowed in Settings keeps refreshing, at its own level, so the app
            // isn't signed out; its token response reports `mcp:read`. A grant approved read-only can't be widened.
            if grant.permissions == .readOnly, grant.accessChangedAt == nil, asked, !OAuthScope.isReadOnly(requested) {
                throw OAuthError.invalidScope("The grant is read-only, so it can't be refreshed with a broader scope.")
            }

            let next = Self.makeSecret(prefix: Self.refreshPrefix)
            var rotated = grant
            if narrowsToReadOnly {
                rotated.permissions = .readOnly
                rotated.scope = OAuthScope.read
            }
            rotated.retiredRefreshHashes.append(grant.refreshHash)
            rotated.retiredRefreshHashes = Array(rotated.retiredRefreshHashes.suffix(Self.maximumRetiredRefreshTokens))
            rotated.refreshHash = Self.hash(next)
            rotated.lastUsedAt = time
            rotated.rotatedAt = time
            rotated.graceRotatedAt = viaGrace ? time : nil
            var changed = grants
            changed[index] = rotated
            try save(changed)
            return OAuthTokens(
                accessToken: issueAccessToken(for: rotated, at: time),
                refreshToken: next,
                expiresIn: Int(Self.accessTokenLifetime),
                scope: rotated.scope ?? Self.scope
            )
        }
    }

    /// The grant that an access token belongs to, if the token is good for `resource` now.
    func authenticate(accessToken: String, resource: String) -> OAuthGrant? {
        guard accessToken.hasPrefix(Self.accessPrefix) else { return nil }
        let digest = Self.hash(accessToken)
        return lock.withLock {
            let time = now()
            guard let entry = accessTokens[digest] else { return nil }
            guard entry.expires > time else {
                accessTokens.removeValue(forKey: digest)
                return nil
            }
            guard entry.resource == resource, !suspended.contains(entry.grantID),
                let index = grants.firstIndex(where: { $0.id == entry.grantID }), grants[index].resource == resource
            else { return nil }
            grants[index].lastUsedAt = time
            scheduleLastUsedSave()
            return grants[index]
        }
    }

    /// Saves `lastUsedAt` soon, once for all the uses until then. The caller holds the lock.
    /// Without this the time reaches storage only with the next save of something else, and a restart loses it.
    private func scheduleLastUsedSave() {
        guard !lastUsedSavePending else { return }
        lastUsedSavePending = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lastUsedSaveDelay) { [weak self] in
            self?.flushLastUsed()
        }
    }

    /// Writes the grants if a use changed one since the last save. A failure is only logged: the next use
    /// or save tries again, and a lost `lastUsedAt` costs nothing but an old date in Settings.
    func flushLastUsed() {
        let saved: Bool = lock.withLock {
            guard lastUsedSavePending else { return false }
            lastUsedSavePending = false
            // Never write over grants that couldn't be read.
            guard loadError == nil else { return false }
            do {
                try storage.save(grants)
                return true
            } catch {
                log.error(
                    "Failed to save when OAuth grants were last used: \(String(describing: error), privacy: .public)"
                )
                return false
            }
        }
        if saved { notifyChange() }
    }

    func grant(id: UUID) -> OAuthGrant? {
        lock.withLock { suspended.contains(id) ? nil : grants.first { $0.id == id } }
    }

    var allGrants: [OAuthGrant] {
        lock.withLock {
            _ = try? loadIfNeeded()
            return grants
        }
    }

    /// Why iMCP can't read its grants, or `nil` if it can.
    var storageError: String? {
        lock.withLock {
            do {
                try loadIfNeeded()
                return nil
            } catch {
                return "iMCP couldn't read its connected apps from the Keychain: \(error.localizedDescription)"
            }
        }
    }

    /// Changes what a grant allows: read-only, or every tool. Its tokens keep working and follow the change at once.
    /// The change wins over an older copy of the grant on a peer Mac.
    func setReadOnly(_ readOnly: Bool, id: UUID) throws {
        defer { notifyChange() }
        try lock.withLock {
            try loadIfNeeded()
            guard !suspended.contains(id), let index = grants.firstIndex(where: { $0.id == id }) else { return }
            var changed = grants
            changed[index].permissions = readOnly ? .readOnly : .allTools
            changed[index].scope = OAuthScope.granted(readOnly: readOnly)
            changed[index].accessChangedAt = now()
            try save(changed)
        }
    }

    /// Ends a grant. Its access and refresh tokens stop working at once.
    /// If iMCP can't save the change, the grant stays unusable and this throws.
    func revoke(id: UUID) throws {
        defer { notifyChange() }
        try lock.withLock { try revokeLocked(id) }
    }

    // MARK: Sharing with a peer Mac

    /// The grants and tombstones that a peer Mac merges, so that an app approved on one Mac keeps working on the other.
    /// Grants hold only hashes of refresh tokens, never the tokens.
    func peerSnapshot() -> OAuthPeerSnapshot {
        lock.withLock {
            _ = try? loadIfNeeded()
            let time = now()
            // A revocation that couldn't be saved yet still ends the grant on the peer.
            var ended = tombstones
            for id in suspended where ended[id] == nil { ended[id] = time }
            let live = grants.filter { !suspended.contains($0.id) }
            let liveIDs = Set(live.map(\.id))
            let tokens = accessTokens.filter { $0.value.expires > time && liveIDs.contains($0.value.grantID) }
                .map { OAuthPeerAccessToken(hash: $0.key, grantID: $0.value.grantID, expires: $0.value.expires) }
                .sorted { $0.hash.base64EncodedString() < $1.hash.base64EncodedString() }
            return OAuthPeerSnapshot(
                grants: live,
                tombstones: ended,
                clients: clientRecords(),
                accessTokens: tokens
            )
        }
    }

    /// Merges a peer Mac's snapshot. The newer copy of each grant wins, and a tombstone on either Mac ends the grant.
    /// Returns whether anything changed.
    ///
    /// The snapshot comes from another machine, so a grant is taken only if it names one of this Mac's own
    /// public MCP URLs (`publicResources`), its client name is cleaned like a registered one, and no more than
    /// ``maximumPeerGrants`` are read.
    @discardableResult
    func mergePeerSnapshot(_ snapshot: OAuthPeerSnapshot, publicResources: Set<String>) throws -> Bool {
        let peerGrants = Self.screenedPeerGrants(snapshot.grants, publicResources: publicResources)
        let changed: Bool = try lock.withLock {
            try loadIfNeeded()
            // Without its tombstones, this Mac could bring back a grant it revoked.
            guard !tombstonesUnreadable else { throw OAuthError.unavailable }
            let time = now()
            var mergedTombstones = tombstones
            for (id, date) in snapshot.tombstones {
                mergedTombstones[id] = max(mergedTombstones[id] ?? date, date)
            }
            // A revocation that couldn't be saved counts as a tombstone, so this save retries it.
            for id in suspended where mergedTombstones[id] == nil { mergedTombstones[id] = time }
            let result = Self.mergeGrants(local: grants, peer: peerGrants, tombstones: mergedTombstones)
            for id in result.forked {
                log.notice("A grant's refresh token rotated on both Macs, so iMCP revoked it")
                mergedTombstones[id] = time
            }
            let clientsAdded = mergeClients(snapshot.clients ?? [])
            adoptPeerAccessTokens(snapshot.accessTokens ?? [], grants: result.grants, at: time)
            let tombstonesChanged = mergedTombstones != tombstones
            let grantsChanged = result.grants != grants
            if tombstonesChanged {
                tombstones = mergedTombstones
                saveTombstones()
            }
            guard grantsChanged else { return clientsAdded }
            let ended = Set(grants.map(\.id)).subtracting(result.grants.map(\.id))
            // Like a revocation: the ended grants stop working now, even if the save fails.
            suspended.formUnion(ended)
            for id in ended { dropAccessTokens(for: id) }
            try save(result.grants)
            suspended.subtract(ended)
            return true
        }
        if changed { notifyChange() }
        return changed
    }

    /// The peer's grants that this Mac may take: only for one of its own public resources, with a clean client
    /// name, and at most ``maximumPeerGrants`` of them.
    static func screenedPeerGrants(_ grants: [OAuthGrant], publicResources: Set<String>) -> [OAuthGrant] {
        if grants.count > maximumPeerGrants {
            log.notice("The peer sent \(grants.count) grants, so iMCP read only \(maximumPeerGrants)")
        }
        return grants.prefix(maximumPeerGrants).compactMap { grant in
            guard publicResources.contains(grant.resource) else { return nil }
            var clean = grant
            clean.clientName = ClientName.sanitized(grant.clientName)
            return clean
        }
    }

    /// The pure merge rule, for tests: drop tombstoned grants, add the peer's new ones,
    /// and for a grant that both have, keep the copy further along its refresh token chain.
    ///
    /// A grant whose refresh token rotated on both Macs from the same point means one Mac took a token that
    /// the other had already replaced: a reused refresh token. That grant comes back in `forked` and ends,
    /// like reuse on one Mac does. So does a grant whose copies are too far apart to compare.
    static func mergeGrants(local: [OAuthGrant], peer: [OAuthGrant], tombstones: [UUID: Date])
        -> (grants: [OAuthGrant], forked: [UUID])
    {
        var result = local.filter { tombstones[$0.id] == nil }
        var forked: [UUID] = []
        for theirs in peer where tombstones[theirs.id] == nil {
            guard let index = result.firstIndex(where: { $0.id == theirs.id }) else {
                result.append(theirs)
                continue
            }
            let ours = result[index]
            guard theirs.clientID == ours.clientID, theirs.resource == ours.resource else { continue }
            let lastUsed = [ours.lastUsedAt, theirs.lastUsedAt].compactMap { $0 }.max()
            switch lineage(ours: ours, theirs: theirs) {
            case .same:
                result[index].lastUsedAt = lastUsed
            case .oursAhead:
                result[index] = joined(winner: ours, loser: theirs, lastUsed: lastUsed)
            case .theirsAhead:
                result[index] = joined(winner: theirs, loser: ours, lastUsed: lastUsed)
            case .forked:
                forked.append(ours.id)
                result.remove(at: index)
                continue
            }
            // The owner's latest access choice wins, whichever Mac it was made on.
            if let theirChange = theirs.accessChangedAt, theirChange > (ours.accessChangedAt ?? .distantPast) {
                result[index].permissions = theirs.permissions
                result[index].scope = theirs.scope
                result[index].accessChangedAt = theirChange
            } else if let ourChange = ours.accessChangedAt, ourChange > (theirs.accessChangedAt ?? .distantPast) {
                result[index].permissions = ours.permissions
                result[index].scope = ours.scope
                result[index].accessChangedAt = ourChange
            }
        }
        return (result, forked)
    }

    enum Lineage: Equatable { case same, oursAhead, theirsAhead, forked }

    static func lineage(ours: OAuthGrant, theirs: OAuthGrant) -> Lineage {
        if ours.refreshHash == theirs.refreshHash { return .same }
        if theirs.retiredRefreshHashes.contains(ours.refreshHash) { return .theirsAhead }
        if ours.retiredRefreshHashes.contains(theirs.refreshHash) { return .oursAhead }
        // Neither copy descends from the other, or they're too far apart to tell: fail closed.
        return .forked
    }

    /// The winner's copy, also remembering the losing copy's current token as retired,
    /// so that presenting it still counts as reuse.
    private static func joined(winner: OAuthGrant, loser: OAuthGrant, lastUsed: Date?) -> OAuthGrant {
        var joined = winner
        var retired = winner.retiredRefreshHashes
        if loser.refreshHash != winner.refreshHash, !retired.contains(loser.refreshHash) {
            retired.append(loser.refreshHash)
        }
        joined.retiredRefreshHashes = Array(retired.suffix(maximumRetiredRefreshTokens))
        joined.lastUsedAt = lastUsed
        return joined
    }

    // MARK: Internals

    private func issueAccessToken(for grant: OAuthGrant, at time: Date) -> String {
        let token = Self.makeSecret(prefix: Self.accessPrefix)
        accessTokens = accessTokens.filter { $0.value.expires > time }
        accessTokens[Self.hash(token)] = AccessEntry(
            grantID: grant.id,
            resource: grant.resource,
            expires: time.addingTimeInterval(Self.accessTokenLifetime)
        )
        return token
    }

    /// The most access tokens taken from one peer snapshot.
    static let maximumPeerAccessTokens = 2000

    /// Accepts the peer's live access tokens for grants this Mac holds, so that a client the other Mac served
    /// isn't sent to refresh after a failover. The caller holds the lock.
    private func adoptPeerAccessTokens(_ tokens: [OAuthPeerAccessToken], grants: [OAuthGrant], at time: Date) {
        let byID = Dictionary(grants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for token in tokens.prefix(Self.maximumPeerAccessTokens) where token.expires > time {
            guard accessTokens[token.hash] == nil, token.hash.count == 32, let grant = byID[token.grantID],
                !suspended.contains(grant.id)
            else { continue }
            // Never longer than a token this Mac would issue now.
            let expires = min(token.expires, time.addingTimeInterval(Self.accessTokenLifetime))
            accessTokens[token.hash] = AccessEntry(grantID: grant.id, resource: grant.resource, expires: expires)
        }
    }

    private func dropAccessTokens(for id: UUID) {
        accessTokens = accessTokens.filter { $0.value.grantID != id }
    }

    private func revokeLocked(_ id: UUID) throws {
        // Stop the tokens first, so that a failed save can't leave them working.
        dropAccessTokens(for: id)
        usedCodes = usedCodes.filter { $0.value.grantID != id }
        suspended.insert(id)
        // The tombstone comes first, so that the peer Mac ends the grant even if this save fails.
        recordTombstones([id], at: now())
        try loadIfNeeded()
        try save(grants.filter { $0.id != id })
        suspended.remove(id)
    }

    private func recordTombstones(_ ids: [UUID], at time: Date) {
        for id in ids { tombstones[id] = time }
        saveTombstones()
    }

    private func clientRecords() -> [OAuthClientRecord] {
        registered.values.sorted { ($0.at, $0.client.id) < ($1.at, $1.client.id) }
            .map {
                OAuthClientRecord(
                    id: $0.client.id,
                    name: $0.client.name,
                    redirectURIs: $0.client.redirectURIs,
                    registeredAt: $0.at
                )
            }
    }

    /// Adds clients that a peer Mac registered, unless iMCP already has them or is full.
    /// A peer's record is checked like a registration, because it comes from another machine.
    /// Returns whether any were added.
    private func mergeClients(_ records: [OAuthClientRecord]) -> Bool {
        var added = false
        for record in records where registered.count < Self.maximumRegisteredClients && registered[record.id] == nil {
            guard record.id.hasPrefix(Self.clientPrefix), record.id.utf8.count <= 128,
                (1 ... 5).contains(record.redirectURIs.count), record.redirectURIs.allSatisfy(Self.isAllowedRedirectURI)
            else { continue }
            let client = OAuthClient(
                id: record.id,
                name: ClientName.sanitized(record.name),
                redirectURIs: record.redirectURIs
            )
            registered[client.id] = (client, min(record.registeredAt, now()))
            added = true
        }
        if added { saveClients() }
        return added
    }

    /// Keeps the registered clients in storage. A failure only means that apps register again after a restart.
    private func saveClients() {
        if clientsUnreadable {
            guard let stored = try? storage.loadClients() else { return }
            addStoredClients(stored)
            clientsUnreadable = false
        }
        do {
            try storage.saveClients(clientRecords())
        } catch {
            log.error("Failed to save OAuth clients: \(String(describing: error), privacy: .public)")
        }
    }

    private func addStoredClients(_ records: [OAuthClientRecord]) {
        for record in records where registered[record.id] == nil && registered.count < Self.maximumRegisteredClients {
            registered[record.id] = (
                OAuthClient(id: record.id, name: record.name, redirectURIs: record.redirectURIs), record.registeredAt
            )
        }
    }

    private func saveTombstones() {
        // Never save over stored tombstones that couldn't be read: read them again first, or keep the new ones
        // in memory only.
        if tombstonesUnreadable {
            guard let stored = try? storage.loadTombstones() else { return }
            tombstones.merge(stored) { max($0, $1) }
            tombstonesUnreadable = false
        }
        do {
            try storage.saveTombstones(tombstones)
        } catch {
            log.error("Failed to save OAuth grant tombstones: \(String(describing: error), privacy: .public)")
        }
    }

    /// Saves the list, and keeps it only if the save works.
    private func save(_ changed: [OAuthGrant]) throws {
        do {
            try storage.save(changed)
        } catch {
            log.error("Failed to save OAuth grants: \(String(describing: error), privacy: .public)")
            throw OAuthError.unavailable
        }
        grants = changed
    }

    private func loadIfNeeded(force: Bool = false) throws {
        guard force || loadError != nil else { return }
        do {
            grants = try storage.load()
            do {
                tombstones = try storage.loadTombstones().merging(tombstones) { max($0, $1) }
                tombstonesUnreadable = false
            } catch {
                log.error("Failed to load OAuth grant tombstones: \(String(describing: error), privacy: .public)")
                tombstonesUnreadable = true
            }
            do {
                addStoredClients(try storage.loadClients())
                clientsUnreadable = false
            } catch {
                log.error("Failed to load OAuth clients: \(String(describing: error), privacy: .public)")
                clientsUnreadable = true
            }
            loadError = nil
        } catch {
            if loadError == nil {
                log.error("Failed to load OAuth grants: \(String(describing: error), privacy: .public)")
            }
            grants = []
            loadError = error
            throw OAuthError.unavailable
        }
    }
}
