import Foundation
import OSLog
import Security

/// An app that the owner approved to use iMCP through public access, such as a cloud agent.
///
/// A grant lives until the owner revokes it, or until its refresh token goes unused for 90 days.
/// iMCP keeps only hashes of the refresh tokens, like it does for access tokens.
struct OAuthGrant: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let clientID: String
    var clientName: String
    /// The host of the redirect URI that the owner approved, shown in Settings.
    var redirectHost: String
    /// The MCP endpoint that the grant's tokens work for, such as `https://mac.example.ts.net/mcp`.
    var resource: String
    var permissions: ToolPermissions
    let createdAt: Date
    var lastUsedAt: Date?
    /// The SHA-256 digest of the current refresh token.
    var refreshHash: Data
    /// Digests of refresh tokens that rotation replaced.
    /// A client that presents one has leaked it or lost track of its tokens, so the grant ends.
    var retiredRefreshHashes: [Data] = []
    /// When the refresh token last rotated, so that two Macs that share grants can tell which copy is newer.
    /// `nil` for a grant that never rotated (or was saved before this field existed).
    var rotatedAt: Date? = nil
    /// When the current refresh token was issued because a client presented the one before it a second time
    /// within the grace window (see ``OAuthAuthority/refreshGraceWindow``), or `nil` if a normal refresh issued it.
    /// The grace works once, so while this is set, presenting the previous token again ends the grant.
    var graceRotatedAt: Date? = nil
    /// The scope that the token response reports: `mcp:read` for a read-only grant, `mcp mcp:write` for a full one.
    /// `nil` for a grant saved before scopes existed, which reports `mcp` as it always did.
    var scope: String? = nil
    /// When the owner last changed the grant's access in Settings, or `nil` if it is as approved.
    /// The newer change wins when two Macs share grants.
    var accessChangedAt: Date? = nil
    /// When the grant's refresh token was last issued or used. A refresh token unused for
    /// ``OAuthAuthority/refreshIdleLifetime`` stops working. `nil` for a grant saved before idle expiry existed,
    /// which iMCP treats as used when it loads the grant, so an update never ends a grant at once.
    var refreshUsedAt: Date? = nil

    var isReadOnly: Bool { permissions == .readOnly }
}

/// A client that registered itself through RFC 7591, as iMCP keeps it beside the grants.
/// A client holds no secret, only the redirect URIs that it may be sent back to.
struct OAuthClientRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var redirectURIs: [String]
    var registeredAt: Date
}

/// What two Macs that share a public hostname exchange, so that each one honors the grants the other made.
struct OAuthPeerSnapshot: Codable, Equatable, Sendable {
    var grants: [OAuthGrant]
    var tombstones: [UUID: Date]
    /// The clients that registered with the sending Mac, so that an app can start a new authorization on either one.
    /// Absent from a snapshot that an older iMCP made, and ignored by an older iMCP that receives it.
    var clients: [OAuthClientRecord]? = nil
    /// The sending Mac's live access tokens, by hash, so that a client keeps working on the other Mac without
    /// refreshing first. Absent from an older iMCP's snapshot.
    var accessTokens: [OAuthPeerAccessToken]? = nil
}

/// An access token as Macs share it: only its hash, the grant it belongs to, and when it ends.
struct OAuthPeerAccessToken: Codable, Equatable, Sendable {
    var hash: Data
    var grantID: UUID
    var expires: Date
}

/// Storage for the complete list of grants.
protocol OAuthGrantStorage {
    func load() throws -> [OAuthGrant]
    func save(_ grants: [OAuthGrant]) throws
    /// Grants that ended, by ID, with when they ended, so that a Mac that shares grants doesn't bring them back.
    func loadTombstones() throws -> [UUID: Date]
    func saveTombstones(_ tombstones: [UUID: Date]) throws
    /// Clients that registered themselves, so that a restart doesn't make every app register again.
    func loadClients() throws -> [OAuthClientRecord]
    func saveClients(_ clients: [OAuthClientRecord]) throws
}

extension OAuthGrantStorage {
    func loadTombstones() throws -> [UUID: Date] { [:] }
    func saveTombstones(_ tombstones: [UUID: Date]) throws {}
    func loadClients() throws -> [OAuthClientRecord] { [] }
    func saveClients(_ clients: [OAuthClientRecord]) throws {}
}

/// Stores grants in memory, for tests.
final class InMemoryOAuthGrantStorage: OAuthGrantStorage {
    var grants: [OAuthGrant] = []
    var failsToSave = false

    func load() throws -> [OAuthGrant] { grants }

    private let counter = NSLock()
    private var _saveCount = 0
    /// How many times the list was saved, for tests.
    var saveCount: Int { counter.withLock { _saveCount } }

    func save(_ grants: [OAuthGrant]) throws {
        if failsToSave { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        counter.withLock { _saveCount += 1 }
        self.grants = grants
    }

    var tombstones: [UUID: Date] = [:]
    func loadTombstones() throws -> [UUID: Date] { tombstones }
    func saveTombstones(_ tombstones: [UUID: Date]) throws { self.tombstones = tombstones }

    var clients: [OAuthClientRecord] = []
    var failsToLoadClients = false
    var failsToSaveClients = false
    func loadClients() throws -> [OAuthClientRecord] {
        if failsToLoadClients { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        return clients
    }
    func saveClients(_ clients: [OAuthClientRecord]) throws {
        if failsToSaveClients { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        self.clients = clients
    }
}

/// Stores the grant list as password data in its own Keychain item,
/// with the same protection as the access token list.
struct KeychainOAuthGrantStorage: OAuthGrantStorage {
    private var baseQuery: [CFString: Any] { query(account: "remote-access-oauth-grants") }

    private func query(account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).oauth-grants",
            kSecAttrAccount: account,
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    func load() throws -> [OAuthGrant] {
        var query = baseQuery
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
        guard let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(errSecDecode)
        }
        return try JSONDecoder().decode([OAuthGrant].self, from: data)
    }

    func save(_ grants: [OAuthGrant]) throws {
        let data = try JSONEncoder().encode(grants)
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

    func loadTombstones() throws -> [UUID: Date] {
        var request = query(account: "remote-access-oauth-tombstones")
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(status == errSecSuccess ? errSecDecode : status)
        }
        return try JSONDecoder().decode([UUID: Date].self, from: data)
    }

    func saveTombstones(_ tombstones: [UUID: Date]) throws {
        let data = try JSONEncoder().encode(tombstones)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query(account: "remote-access-oauth-tombstones")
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

    func loadClients() throws -> [OAuthClientRecord] {
        var request = query(account: "remote-access-oauth-clients")
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(status == errSecSuccess ? errSecDecode : status)
        }
        return try JSONDecoder().decode([OAuthClientRecord].self, from: data)
    }

    func saveClients(_ clients: [OAuthClientRecord]) throws {
        let data = try JSONEncoder().encode(clients)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query(account: "remote-access-oauth-clients")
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
}
