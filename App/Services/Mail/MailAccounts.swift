import Envelope
import Foundation
import SQLite3

/// The person's read-only grant of the Mail folder (`~/Library/Mail`), kept as
/// a security-scoped bookmark under `mailDirectoryBookmarkKey`.
///
/// Native Mail reads (Envelope Index, `.emlx` bodies, and rule plists) run under
/// this read-only bookmark, while writes and rule toggles go through Mail
/// scripting. Renewal recreates a stale bookmark as read-only. Resolution uses
/// `[.withSecurityScope, .withoutUI]`.
///
/// `expectedFolder` is the only folder a stored bookmark may resolve to.
/// Production leaves it at the account's `~/Library/Mail`; tests inject a
/// temporary folder with its own defaults, as the Notes grant tests inject
/// theirs. With no bookmark stored, reads fall back to the default path
/// exactly as they did before this type existed.
final class MailDirectoryGrant: @unchecked Sendable {
    static let defaultsKey = mailDirectoryBookmarkKey
    private static let accessLevelKey = "me.mattt.iMCP.mailDirectoryBookmarkAccessLevel"

    /// Whether a stored bookmark opens the folder read-only or read-write.
    enum AccessLevel: String, Equatable {
        /// Mirrors `.securityScopeAllowOnlyReadAccess` at creation time.
        case readOnly = "readOnly"
        /// A `.withSecurityScope` bookmark with no read-only restriction.
        case readWrite = "readWrite"
    }

    /// Why a Mail folder grant operation did not run, worded for the client
    /// and for Settings.
    enum Failure: LocalizedError, CustomStringConvertible, Equatable {
        var description: String { errorDescription ?? "Mail folder access was refused" }
        case notGranted
        case unusable
        case wrongFolder

        var errorDescription: String? {
            switch self {
            case .notGranted:
                return
                    "iMCP+ has no access to your Mail folder yet. Open iMCP+ Settings, choose Mail, and use \"Grant Mail Folder Access\" to grant ~/Library/Mail, then try again."
            case .unusable:
                return
                    "The saved access to your Mail folder no longer works. Open iMCP+ Settings, choose Mail, and grant the Mail folder again."
            case .wrongFolder:
                return "Choose your Mail folder (~/Library/Mail)."
            }
        }
    }

    /// The guidance a rule write gives when the stored grant is read-only.
    static let readWriteRegrantGuidance =
        "Open iMCP+ Settings, choose Mail, and grant the Mail folder again: a read-write grant lets iMCP+ turn rules on and off, and reading works with either grant."

    let expectedFolder: URL
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, expectedFolder: URL? = nil) {
        self.defaults = defaults
        self.expectedFolder =
            (expectedFolder
            ?? FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Mail", isDirectory: true))
            .standardizedFileURL
    }

    var hasGrant: Bool {
        defaults.data(forKey: Self.defaultsKey) != nil
    }

    /// The stored bookmark's level, or nil when nothing is stored. Mail folder
    /// grants are read-only; rule toggles use Apple Mail scripting instead of
    /// mutating files in `~/Library/Mail`.
    var accessLevel: AccessLevel? {
        guard hasGrant else { return nil }
        return .readOnly
    }

    /// Rule writes use Apple Mail scripting, never direct writes to the Mail folder.
    var ruleWritesAllowed: Bool {
        true
    }

    /// Stores a read-only security-scoped bookmark for the folder the person
    /// chose in the panel. Throws `wrongFolder` unless it is the expected Mail
    /// folder.
    func storeGrant(for url: URL, accessLevel _: AccessLevel = .readOnly) throws {
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.wrongFolder }
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(bookmark, forKey: Self.defaultsKey)
        defaults.set(AccessLevel.readOnly.rawValue, forKey: Self.accessLevelKey)
    }

    func removeGrant() {
        defaults.removeObject(forKey: Self.defaultsKey)
        defaults.removeObject(forKey: Self.accessLevelKey)
    }

    /// The stored folder and whether its bookmark is stale, or throws
    /// `notGranted` while nothing is stored and `unusable` while the bookmark
    /// resolves to no folder or to the wrong one. Either level resolves here;
    /// the level only decides what the opened scope may do.
    func resolvedURL() throws -> (url: URL, isStale: Bool) {
        guard let bookmarkData = defaults.data(forKey: Self.defaultsKey) else { throw Failure.notGranted }
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw Failure.unusable
        }
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.unusable }
        return (url, isStale)
    }

    /// Runs `operation` on the Mail folder inside the grant's scope, or throws
    /// `notGranted` while there is none and `unusable` while the stored
    /// bookmark resolves to no folder or to the wrong one. A stale bookmark is
    /// renewed in its own level while the folder is open.
    func withAccess<T>(_ operation: (URL) throws -> T) throws -> T {
        let (url, isStale) = try resolvedURL()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try operation(url.standardizedFileURL)
    }

    /// The async form of `withAccess`, for work that suspends inside the scope.
    func withAccess<T>(_ operation: (URL) async throws -> T) async throws -> T {
        let (url, isStale) = try resolvedURL()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try await operation(url.standardizedFileURL)
    }

    /// A stale bookmark still resolves. Renew it read-only while the folder URL
    /// is open; if that fails, this resolution still works, so keep the old one
    /// and try next time.
    func renewIfStale(_ url: URL, isStale: Bool) {
        guard isStale, hasGrant else { return }
        guard
            let renewed = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        else { return }
        defaults.set(renewed, forKey: Self.defaultsKey)
        defaults.set(AccessLevel.readOnly.rawValue, forKey: Self.accessLevelKey)
    }

    private static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

// MARK: - Accounts folder grant and account directory (read-parity slice)

/// The person's read-only grant of `~/Library/Accounts`, kept as a
/// security-scoped bookmark like the Notes Downloads grant
/// (`NotesDownloadsGrant` in NotesExport.swift) it mirrors.
///
/// The Mail folder grant covers `~/Library/Mail` only; Accounts4.sqlite
/// sits outside it, so the account names, types and special-mailbox
/// settings Mail records there need their own grant. The grant is
/// read-only, resolved per read, renewed when stale, and refuses unless
/// the bookmark resolves to the real Accounts folder. Without a grant
/// the account reads refuse precisely (`notGranted`) and the
/// Envelope-derived answers stand; nothing falls back to a guessed path
/// inside the sandbox container.
///
/// `expectedFolder` is the deliverable the tools name and the only folder
/// a stored bookmark may resolve to. Production leaves it nil for the
/// account's real Accounts folder; tests inject a temporary one.
final class MailAccountsGrant: @unchecked Sendable {
    static let defaultsKey = "me.mattt.iMCP.mailAccountsBookmark"

    /// The account's real Accounts folder, found through the account
    /// record because the sandbox gives this process a container home.
    static var realAccountsURL: URL {
        let home = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Accounts", isDirectory: true)
            .standardizedFileURL
    }

    /// Why an Accounts read did not run, worded for the client and Settings.
    enum Failure: LocalizedError, CustomStringConvertible, Equatable {
        var description: String { errorDescription ?? "Accounts access was refused" }
        case notGranted
        case unusable
        case wrongFolder

        var errorDescription: String? {
            switch self {
            case .notGranted:
                return
                    "iMCP+ has no access to your Accounts folder yet, so account names, types and special-mailbox settings in ~/Library/Accounts/Accounts4.sqlite were not read. Open iMCP+ Settings, choose Mail, and use \"Grant Accounts Access\" to grant your Accounts folder (~/Library/Accounts), then try again."
            case .unusable:
                return
                    "The saved access to your Accounts folder no longer works, so account records were not read. Open iMCP+ Settings, choose Mail, and grant the Accounts folder again."
            case .wrongFolder:
                return "Choose your Accounts folder (~/Library/Accounts)."
            }
        }
    }

    let expectedFolder: URL
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, expectedFolder: URL? = nil) {
        self.defaults = defaults
        self.expectedFolder = (expectedFolder ?? Self.realAccountsURL).standardizedFileURL
    }

    var hasGrant: Bool {
        defaults.data(forKey: Self.defaultsKey) != nil
    }

    /// Stores a read-only bookmark for the folder the person chose.
    /// Throws `wrongFolder` unless it is the expected Accounts folder.
    func storeGrant(for url: URL) throws {
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.wrongFolder }
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(bookmark, forKey: Self.defaultsKey)
    }

    func removeGrant() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Runs `operation` on the real Accounts folder inside the grant.
    func withAccess<T>(_ operation: (URL) throws -> T) throws -> T {
        let (url, isStale) = try resolvedFolder()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try operation(url.standardizedFileURL)
    }

    func withAccess<T>(_ operation: (URL) async throws -> T) async throws -> T {
        let (url, isStale) = try resolvedFolder()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try await operation(url.standardizedFileURL)
    }

    private func resolvedFolder() throws -> (url: URL, isStale: Bool) {
        guard let bookmarkData = defaults.data(forKey: Self.defaultsKey) else { throw Failure.notGranted }
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw Failure.unusable
        }
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.unusable }
        return (url, isStale)
    }

    private func renewIfStale(_ url: URL, isStale: Bool) {
        guard isStale,
            let renewed = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        else { return }
        defaults.set(renewed, forKey: Self.defaultsKey)
    }

    private static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// One mailbox as the account directory reads it.
struct MailMailboxDescriptor: Sendable, Equatable {
    let accountID: String?
    let url: String?
    let name: String?
    let role: MailMailboxRole?
}

/// One account record from Accounts4.sqlite, as the engine reports it
/// (engine/accounts.py `Account.to_json`), plus the native `@id`.
struct MailAccountRecord: Sendable, Equatable {
    let id: String
    let name: String
    let type: String
    var addresses: [String] = []
    var roles: [String: String] = [:]
    var roleSource: String = "heuristic"
    var diskRoot: String?
    var gmailLabelStores: Bool = false
    var parentID: String?
    var parentName: String?
    var parentType: String?

    var value: Value {
        var object: [String: Value] = [
            "@id": .string(id),
            "id": .string(id),
            "name": .string(name),
            "type": .string(type),
            "addresses": .array(addresses.map(Value.string)),
            "specialMailboxes": .object(roles.mapValues(Value.string)),
            "diskRoot": diskRoot.map(Value.string) ?? .null,
            "roleSource": .string(roleSource),
            "gmailLabelStores": .bool(gmailLabelStores),
        ]
        if let parentID {
            object["parent"] = .object([
                "id": .string(parentID),
                "name": .string(parentName ?? ""),
                "type": .string(parentType ?? ""),
            ])
        }
        return .object(object)
    }

    /// The role this account's special-mailbox settings name for one
    /// mailbox path and name, as the engine's `_role_from_account` does.
    func role(forPath path: String, name: String?) -> MailMailboxRole? {
        func norm(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespaces).lowercased()
                .replacingOccurrences(of: "\\", with: "/")
        }
        let pathNormalized = norm(path)
        let nameNormalized = norm(name ?? "")
        for key in ["drafts", "sent", "junk", "trash", "archive", "outbox", "all-mail"] {
            guard let mapped = roles[key] else { continue }
            let mappedNormalized = norm(mapped)
            if pathNormalized == mappedNormalized || nameNormalized == mappedNormalized
                || pathNormalized.hasSuffix("/" + mappedNormalized)
            {
                return MailMailboxRole(rawValue: key)
            }
        }
        return nil
    }
}

/// The loaded account directory: account records plus load warnings
/// (`accounts_unreadable`, `accounts_properties_unreadable`).
struct MailAccountDirectory: Sendable, Equatable {
    let accounts: [MailAccountRecord]
    let warnings: [String]

    func account(id: String) -> MailAccountRecord? {
        accounts.first { $0.id.lowercased() == id.lowercased() }
    }

    /// The engine's `match_account`: exact id/name/address first, then a
    /// unique-ish partial, ties broken toward a real mail-store account.
    func firstMatch(token: String) -> MailAccountRecord? {
        let needle = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        func rank(_ account: MailAccountRecord) -> Int {
            MailAccountsDirectory.storeTypes.contains(account.type) ? 1 : 0
        }
        func best(_ pool: [MailAccountRecord]) -> MailAccountRecord? {
            var winner: MailAccountRecord?
            for account in pool where winner == nil || rank(account) > rank(winner!) {
                winner = account
            }
            return winner
        }
        let exact = accounts.filter {
            $0.id.lowercased() == needle || $0.name.lowercased() == needle
                || $0.addresses.contains { $0.lowercased() == needle }
        }
        if let winner = best(exact) { return winner }
        let partial = accounts.filter {
            $0.name.lowercased().contains(needle) || $0.id.lowercased().contains(needle)
                || $0.addresses.contains { $0.lowercased().contains(needle) }
        }
        return best(partial)
    }
}

/// Accounts4.sqlite records, mailbox roles, and the directory assembly.
///
/// Ported from MailCTL's `accounts.py` (Federico Viticci, MIT licensed):
/// the ZACCOUNT/ZACCOUNTTYPE/ZACCOUNTPROPERTY read, NSKeyedArchiver
/// decoding of dataclass properties and property values, parent-chain
/// address and name inheritance, the dataclass special-mailbox roles
/// (`roleSource: "accounts"`), the Gmail-label detection, and the
/// heuristic role fill the engine applies when an account names none.
enum MailAccountsDirectory {
    static let storeTypes: Set<String> = [
        "com.apple.account.IMAP",
        "com.apple.account.IMAPMail",
        "com.apple.account.Exchange",
        "com.apple.account.OnMyDevice",
        "com.apple.account.POP",
    ]

    /// Dataclass keys Mail uses for the special mailboxes, role names in
    /// the order the engine tries them.
    static let roleKeys: [(key: String, role: String)] = [
        ("DraftsMailboxName", "drafts"),
        ("SentMessagesMailboxName", "sent"),
        ("JunkMailboxName", "junk"),
        ("TrashMailboxName", "trash"),
        ("ArchiveMailboxName", "archive"),
        ("OutboxMailboxName", "outbox"),
    ]

    private static let childAddressKeys = ["IdentityEmailAddress", "EmailAliases", "email-address"]
    private static let parentAddressKeys = ["primaryEmail", "appleIDAliases", "EmailAliases"]

    /// The percent-decoded path segments a mailbox URL names.
    private static func decodedSegments(ofURL url: String?) -> [String] {
        guard let url, let components = URLComponents(string: url) else { return [] }
        return components.percentEncodedPath
            .split(separator: "/")
            .compactMap { String($0).removingPercentEncoding }
    }

    static func stripMboxSuffix(_ component: String) -> String {
        guard component.lowercased().hasSuffix(".mbox") else { return component }
        return String(component.dropLast(5))
    }

    /// Whether a path segment names a Mail store version folder (`V10`).
    private static func isVersionSegment(_ segment: String) -> Bool {
        guard segment.count >= 2, let first = segment.first, first == "V" || first == "v" else { return false }
        return segment.dropFirst().allSatisfy { $0.isNumber }
    }

    /// The on-disk account folder and in-account segments a file mailbox URL
    /// names, reversing `MailLocator.mboxPath`: the folder after the store
    /// version folder is the account, and the folders after it are the
    /// mailbox path with their `.mbox` suffixes stripped. A file URL with a
    /// host (`file://<account>/…`) names that host as the account instead;
    /// one outside any version folder falls back to its last two segments.
    private static func fileMailboxParts(ofURL url: String?) -> (accountID: String?, segments: [String])? {
        guard let url, let components = URLComponents(string: url),
            components.scheme?.lowercased() == "file"
        else { return nil }
        let segments = decodedSegments(ofURL: url)
        if let host = components.host, !host.isEmpty, host.lowercased() != "localhost" {
            return (host.removingPercentEncoding ?? host, segments.map(stripMboxSuffix))
        }
        if let marker = segments.lastIndex(where: isVersionSegment), segments.count > marker + 1 {
            return (segments[marker + 1], segments[(marker + 2)...].map(stripMboxSuffix))
        }
        guard segments.count >= 2 else { return (nil, segments.map(stripMboxSuffix)) }
        return (segments[segments.count - 2], [stripMboxSuffix(segments[segments.count - 1])])
    }

    /// The mailbox path a mailbox URL names: percent-decoded segments
    /// joined with `/`, as the engine's `parse_mailbox_url` splits them.
    /// A file URL (an On My Mac mailbox) instead names its folder inside
    /// its account folder, as `fileMailboxParts` derives it.
    static func path(ofURL url: String?) -> String {
        if let parts = fileMailboxParts(ofURL: url) {
            return parts.segments.joined(separator: "/")
        }
        return decodedSegments(ofURL: url).joined(separator: "/")
    }

    /// The account identifier a mailbox URL names (its host, unquoted), or
    /// for a file URL the account folder its path names.
    static func accountID(ofURL url: String?) -> String? {
        if let parts = fileMailboxParts(ofURL: url), let accountID = parts.accountID {
            return accountID.isEmpty ? nil : accountID
        }
        guard let url, let components = URLComponents(string: url) else { return nil }
        let raw = components.host ?? components.user ?? ""
        let decoded = raw.removingPercentEncoding ?? raw
        return decoded.isEmpty ? nil : decoded
    }

    /// The heuristic role of a path/name pair (engine `heuristic_role`).
    static func heuristicRole(path: String, name: String) -> MailMailboxRole? {
        let last = name.lowercased()
        let pathLower = path.lowercased()
        let candidates: Set<String> = [pathLower.trimmingCharacters(in: CharacterSet(charactersIn: "/")), last]
        for (role, aliases) in MailMailboxRole.heuristicTableForDirectory {
            if aliases.contains(last) || aliases.contains(pathLower) || !candidates.intersection(aliases).isEmpty {
                return role
            }
        }
        return nil
    }

    /// One ZACCOUNT row before parent-chain resolution.
    private struct RawAccount {
        let pk: Int64
        let identifier: String
        let description: String?
        let username: String?
        let dataclass: MailIndexValue?
        let typeID: String
        let parentPK: Int64?
        let props: [String: Any]
    }

    /// Loads account records from one Accounts4.sqlite, filtered to the
    /// wanted identifiers when given (case-insensitive). A missing or
    /// unreadable database answers no accounts with the
    /// `accounts_unreadable` warning, as the engine's loader does.
    static func loadAccountsDB(
        dbURL: URL,
        wantedIDs: Set<String>? = nil
    ) -> (accounts: [MailAccountRecord], warnings: [String]) {
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return ([], ["accounts_unreadable"])
        }
        var warnings: [String] = []
        let database: MailAccountsDatabase
        do {
            database = try MailAccountsDatabase(url: dbURL)
        } catch {
            return ([], ["accounts_unreadable"])
        }
        defer { database.close() }
        do {
            let columns = database.tableColumns("ZACCOUNT")
            let parentSQL =
                columns.contains("ZPARENTACCOUNT") ? "a.ZPARENTACCOUNT AS parent_pk" : "NULL AS parent_pk"
            let rows = try database.query(
                """
                SELECT a.Z_PK AS pk, a.ZIDENTIFIER AS identifier, a.ZACCOUNTDESCRIPTION AS description, \
                a.ZUSERNAME AS username, a.ZDATACLASSPROPERTIES AS dataclass, \(parentSQL), \
                t.ZIDENTIFIER AS type_id FROM ZACCOUNT a \
                LEFT JOIN ZACCOUNTTYPE t ON t.Z_PK = a.ZACCOUNTTYPE
                """,
                []
            )
            var propsByOwner: [Int64: [String: Any]] = [:]
            do {
                let propRows = try database.query("SELECT ZOWNER, ZKEY, ZVALUE FROM ZACCOUNTPROPERTY", [])
                for row in propRows {
                    guard let owner = row["ZOWNER"]?.int64Value, let key = row["ZKEY"]?.textValue else { continue }
                    propsByOwner[owner, default: [:]][key] = unarchive(row["ZVALUE"]) ?? NSNull()
                }
            } catch {
                warnings.append("accounts_properties_unreadable")
            }
            var rawByPK: [Int64: RawAccount] = [:]
            var rawRows: [RawAccount] = []
            for row in rows {
                guard let identifier = row["identifier"]?.textValue, !identifier.isEmpty,
                    let pk = row["pk"]?.int64Value
                else { continue }
                let raw = RawAccount(
                    pk: pk,
                    identifier: identifier,
                    description: row["description"]?.textValue,
                    username: row["username"]?.textValue,
                    dataclass: row["dataclass"],
                    typeID: row["type_id"]?.textValue ?? "unknown",
                    parentPK: row["parent_pk"]?.int64Value,
                    props: propsByOwner[pk] ?? [:]
                )
                rawByPK[pk] = raw
                rawRows.append(raw)
            }
            var accounts: [MailAccountRecord] = []
            for raw in rawRows {
                let parents = parentChain(from: raw.parentPK, byPK: rawByPK)
                var addresses: [String] = []
                collectNamedAddresses(raw.props, keys: childAddressKeys, into: &addresses)
                appendUsername(raw.username, into: &addresses)
                if addresses.isEmpty {
                    for parent in parents {
                        appendUsername(parent.username, into: &addresses)
                        collectNamedAddresses(parent.props, keys: parentAddressKeys, into: &addresses)
                        if !addresses.isEmpty { break }
                    }
                }
                let name = accountName(
                    description: raw.description,
                    identifier: raw.identifier,
                    addresses: addresses,
                    props: raw.props,
                    parents: parents
                )
                let (roles, gmail, source) = rolesFromDataclass(raw.dataclass)
                let parent = parents.first
                accounts.append(
                    MailAccountRecord(
                        id: raw.identifier,
                        name: name,
                        type: raw.typeID,
                        addresses: addresses,
                        roles: roles,
                        roleSource: source,
                        gmailLabelStores: gmail,
                        parentID: parent?.identifier,
                        parentName: parent.map(parentDisplayName),
                        parentType: parent?.typeID
                    )
                )
            }
            if let wantedIDs {
                let wantedUpper = Set(wantedIDs.map { $0.uppercased() })
                accounts = accounts.filter { wantedUpper.contains($0.id.uppercased()) }
            }
            return (accounts, warnings)
        } catch {
            warnings.append("accounts_unreadable")
            return ([], warnings)
        }
    }

    /// The full directory over one mail root: wanted identifiers from the
    /// mailbox URLs and the on-disk account folders, stub accounts for the
    /// wanted identifiers the database does not name, heuristic role fill,
    /// and Gmail-label detection, as the engine's `load_directory` does.
    static func load(
        dbURL: URL,
        mailboxDescriptors: [MailMailboxDescriptor],
        mailRoot: URL
    ) -> (accounts: [MailAccountRecord], warnings: [String]) {
        var wanted: Set<String> = []
        for descriptor in mailboxDescriptors {
            if let accountID = descriptor.accountID ?? accountID(ofURL: descriptor.url) {
                wanted.insert(accountID)
            }
        }
        if let children = try? FileManager.default.contentsOfDirectory(atPath: mailRoot.path) {
            for child in children where child != "MailData" && child.count >= 8 {
                var isDirectory = ObjCBool(false)
                let path = mailRoot.appendingPathComponent(child).path
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                    wanted.insert(child)
                }
            }
        }
        var (accounts, warnings) = loadAccountsDB(
            dbURL: dbURL,
            wantedIDs: wanted.isEmpty ? nil : wanted
        )
        if accounts.isEmpty, !wanted.isEmpty {
            warnings.append(warnings.contains("accounts_unreadable") ? "roleSource:heuristic" : "accounts_unreadable")
            accounts = wanted.sorted().map {
                MailAccountRecord(id: $0, name: $0, type: "unknown")
            }
        }
        for index in accounts.indices where accounts[index].diskRoot == nil {
            let disk = mailRoot.appendingPathComponent(accounts[index].id)
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: disk.path, isDirectory: &isDirectory), isDirectory.boolValue {
                accounts[index].diskRoot = disk.path
            }
        }
        let have = Set(accounts.map { $0.id.uppercased() })
        for ident in wanted.sorted() where !have.contains(ident.uppercased()) {
            let disk = mailRoot.appendingPathComponent(ident)
            var isDirectory = ObjCBool(false)
            let exists =
                FileManager.default.fileExists(atPath: disk.path, isDirectory: &isDirectory) && isDirectory.boolValue
            accounts.append(
                MailAccountRecord(
                    id: ident,
                    name: ident,
                    type: "unknown",
                    diskRoot: exists ? disk.path : nil
                )
            )
        }

        // Mailbox views for the heuristic fill and Gmail detection: the
        // account-corrected role where the account names one, else the
        // guessed role.
        struct BoxInfo {
            let accountID: String
            let path: String
            let name: String
            let role: MailMailboxRole?
            let url: String?
        }
        var boxes: [BoxInfo] = []
        let byID = Dictionary(
            accounts.map { ($0.id.uppercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for descriptor in mailboxDescriptors {
            let path = path(ofURL: descriptor.url)
            let name =
                path.split(separator: "/").last.map(String.init)
                ?? descriptor.name.map(stripMboxSuffix) ?? ""
            let accountID = descriptor.accountID ?? accountID(ofURL: descriptor.url) ?? ""
            var role: MailMailboxRole?
            if let account = byID[accountID.uppercased()] {
                role = account.role(forPath: path, name: name)
            }
            if role == nil {
                role = descriptor.role ?? heuristicRole(path: path, name: name)
            }
            boxes.append(BoxInfo(accountID: accountID, path: path, name: name, role: role, url: descriptor.url))
        }

        // Fill empty special-mailbox maps from mailbox and on-disk folder
        // names, as `apply_heuristic_account_roles` does.
        for index in accounts.indices where accounts[index].roles.isEmpty {
            var filled: [String: String] = [:]
            for box in boxes where box.accountID.lowercased() == accounts[index].id.lowercased() {
                if let role = box.role ?? heuristicRole(path: box.path, name: box.name) {
                    if filled[role.rawValue] == nil {
                        filled[role.rawValue] = box.path.isEmpty ? box.name : box.path
                    }
                }
            }
            if let diskRoot = accounts[index].diskRoot,
                let children = try? FileManager.default.contentsOfDirectory(atPath: diskRoot)
            {
                for child in children {
                    let name = child.hasSuffix(".mbox") ? String(child.dropLast(5)) : child
                    if let role = heuristicRole(path: name, name: name), filled[role.rawValue] == nil {
                        filled[role.rawValue] = name
                    }
                }
            }
            if !filled.isEmpty {
                accounts[index].roles = filled
                accounts[index].roleSource = "heuristic"
            }
        }

        // An account with a `[Gmail]` mailbox keeps its mailboxes as Gmail
        // labels even when Accounts4 does not say so. The URL stores it
        // percent-encoded, so decode before looking.
        for box in boxes {
            guard let url = box.url, let decoded = url.removingPercentEncoding else { continue }
            if !decoded.lowercased().contains("/[gmail]") { continue }
            guard let accountID = accountID(ofURL: decoded) ?? (box.accountID.isEmpty ? nil : box.accountID),
                let accountIndex = accounts.firstIndex(where: { $0.id.lowercased() == accountID.lowercased() })
            else { continue }
            accounts[accountIndex].gmailLabelStores = true
        }

        if boxes.contains(where: { $0.role != nil }),
            !accounts.contains(where: { $0.roleSource == "accounts" }),
            !warnings.contains("accounts_unreadable"),
            !FileManager.default.fileExists(atPath: dbURL.path)
        {
            warnings.append("roleSource:heuristic")
        }
        return (accounts, warnings)
    }

    // MARK: Decoding helpers

    /// Decodes one stored property value: an NSKeyedArchiver blob through
    /// the keyed-archiver walk, a plain plist value as itself, text as text.
    static func unarchive(_ value: MailIndexValue?) -> Any? {
        guard let value else { return nil }
        switch value.kind {
        case .blob(let data):
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
                return String(data: data, encoding: .utf8)
            }
            if let dict = plist as? [String: Any] {
                if dict["$objects"] != nil || dict["$top"] != nil {
                    return MailPlists.walkKeyedArchiver(dict)
                }
                return dict
            }
            return plist
        case .text(let text):
            return text
        case .integer(let number):
            return Int(clamping: number)
        case .double(let number):
            return number
        case .null:
            return nil
        }
    }

    private static func looksLikeEmail(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.contains("@") && !trimmed.contains(" ")
    }

    private static func collectAddresses(_ decoded: Any?, into addresses: inout [String], depth: Int = 0) {
        // Depth-capped: the input is Mail's own plists, but a corrupt or
        // crafted one must not stack-overflow the walk.
        guard let decoded, depth <= 64 else { return }
        if looksLikeEmail(decoded), let text = decoded as? String {
            if !addresses.contains(text) { addresses.append(text) }
            return
        }
        if let array = decoded as? [Any] {
            for item in array { collectAddresses(item, into: &addresses, depth: depth + 1) }
            return
        }
        if let dict = decoded as? [String: Any] {
            for item in dict.values { collectAddresses(item, into: &addresses, depth: depth + 1) }
        }
    }

    private static func appendUsername(_ username: String?, into addresses: inout [String]) {
        if looksLikeEmail(username), let username, !addresses.contains(username) {
            addresses.append(username)
        }
    }

    private static func collectNamedAddresses(_ props: [String: Any], keys: [String], into addresses: inout [String]) {
        for key in keys {
            collectAddresses(props[key], into: &addresses)
        }
    }

    private static func parentChain(from startPK: Int64?, byPK: [Int64: RawAccount]) -> [RawAccount] {
        var chain: [RawAccount] = []
        var seen: Set<Int64> = []
        var pk = startPK
        while let current = pk, !seen.contains(current) {
            seen.insert(current)
            guard let row = byPK[current] else { break }
            chain.append(row)
            pk = row.parentPK
        }
        return chain
    }

    private static func accountName(
        description: String?,
        identifier: String,
        addresses: [String],
        props: [String: Any],
        parents: [RawAccount]
    ) -> String {
        func nonEmpty(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let text = nonEmpty(description) { return text }
        for parent in parents {
            if let text = nonEmpty(parent.description) { return text }
        }
        for parent in parents {
            if let text = nonEmpty(parent.username) { return text }
        }
        var propMaps = [props]
        for parent in parents { propMaps.append(parent.props) }
        for map in propMaps {
            if let full = nonEmpty(map["ACPropertyFullName"] as? String) { return full }
        }
        if let first = addresses.first { return first }
        return identifier
    }

    private static func parentDisplayName(_ parent: RawAccount) -> String {
        func nonEmpty(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nonEmpty(parent.description) ?? nonEmpty(parent.username) ?? parent.identifier
    }

    private static func truthy(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return !text.isEmpty }
        if let flag = value as? Bool { return flag }
        return false
    }

    /// The dataclass special-mailbox roles and Gmail-label flag for one
    /// account (engine `_roles_from_dataclass`).
    private static func rolesFromDataclass(
        _ raw: MailIndexValue?
    ) -> (roles: [String: String], gmailLabelStores: Bool, source: String) {
        var roles: [String: String] = [:]
        guard let decoded = unarchive(raw), let dict = decoded as? [String: Any] else {
            return (roles, false, "heuristic")
        }
        let mailProps: [String: Any]
        if let mail = dict["com.apple.Dataclass.Mail"] as? [String: Any] {
            mailProps = mail
        } else if roleKeys.contains(where: { dict[$0.key] != nil }) {
            mailProps = dict
        } else {
            mailProps = [:]
        }
        guard !mailProps.isEmpty else { return (roles, false, "heuristic") }
        for (key, role) in roleKeys {
            if let value = mailProps[key] as? String, !value.isEmpty {
                roles[role] = value
            }
        }
        let allMailDefined = truthy(mailProps["HasServerDefinedAllMailMailbox"])
        let gmailLabels = truthy(mailProps["ShouldUseGmailLabelStores"])
        if allMailDefined || gmailLabels {
            let joined = mailProps.values.map { "\($0)" }.joined(separator: " ")
            if !joined.contains("All Mail") {
                if roles["all-mail"] == nil { roles["all-mail"] = "[Gmail]/All Mail" }
            } else {
                for value in mailProps.values {
                    if let text = value as? String, text.lowercased().hasSuffix("all mail") {
                        roles["all-mail"] = text
                    }
                }
            }
        }
        if allMailDefined, roles["all-mail"] == nil {
            roles["all-mail"] = "[Gmail]/All Mail"
        }
        return (roles, gmailLabels, roles.isEmpty ? "heuristic" : "accounts")
    }
}

extension MailMailboxRole {
    /// The engine's `HEURISTIC_ROLES` table, shared with the directory's
    /// path/name heuristic (the name-based guess above uses the same table).
    fileprivate static var heuristicTableForDirectory: [(MailMailboxRole, [String])] {
        [
            (.inbox, ["inbox"]),
            (.drafts, ["drafts"]),
            (.sent, ["sent messages", "sent mail", "sent"]),
            (.junk, ["junk", "spam"]),
            (.trash, ["deleted messages", "trash"]),
            (.archive, ["archive"]),
            (.allMail, ["all mail", "[gmail]/all mail"]),
            (.outbox, ["outbox"]),
            (.sendLater, ["sendlater", "send later"]),
        ]
    }
}

/// A read-only connection to Accounts4.sqlite, opened directly under the
/// Accounts grant. No journal-mode demands: that rule is Envelope's, and
/// this database answers the same read-only either way.
private final class MailAccountsDatabase {
    private var connection: OpaquePointer?

    init(url: URL) throws {
        let uri = url.absoluteString + "?mode=ro"
        var connection: OpaquePointer?
        let flags = Int32(SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_URI)
        guard sqlite3_open_v2(uri, &connection, flags, nil) == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(connection)
            throw MailIndexError.indexNotReadable(message)
        }
        sqlite3_busy_timeout(connection, 300)
        self.connection = connection
    }

    func close() {
        if let connection {
            sqlite3_close(connection)
            self.connection = nil
        }
    }

    deinit { close() }

    func tableColumns(_ table: String) -> Set<String> {
        guard let connection else { return [] }
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        guard let rows = try? Self.rows(connection: connection, sql: "PRAGMA table_info(\"\(escaped)\")", bindings: [])
        else {
            return []
        }
        return Set(rows.compactMap { $0["name"]?.textValue })
    }

    func query(_ sql: String, _ bindings: [MailIndexBinding]) throws -> [[String: MailIndexValue]] {
        guard let connection else {
            throw MailIndexError.queryFailed("the Accounts database connection is closed")
        }
        return try Self.rows(connection: connection, sql: sql, bindings: bindings)
    }

    private static func rows(
        connection: OpaquePointer,
        sql: String,
        bindings: [MailIndexBinding]
    ) throws -> [[String: MailIndexValue]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw MailIndexError.queryFailed(String(cString: sqlite3_errmsg(connection)))
        }
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch binding {
            case .text(let text):
                result = sqlite3_bind_text(statement, index, text, -1, mailIndexSQLiteTransient)
            case .integer(let value):
                result = sqlite3_bind_int64(statement, index, value)
            case .double(let value):
                result = sqlite3_bind_double(statement, index, value)
            }
            guard result == SQLITE_OK else {
                throw MailIndexError.queryFailed(String(cString: sqlite3_errmsg(connection)))
            }
        }
        var results: [[String: MailIndexValue]] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            var row: [String: MailIndexValue] = [:]
            for column in 0 ..< sqlite3_column_count(statement) {
                guard let name = sqlite3_column_name(statement, column) else { continue }
                row[String(cString: name)] = value(statement: statement, column: column)
            }
            results.append(row)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            throw MailIndexError.queryFailed(String(cString: sqlite3_errmsg(connection)))
        }
        return results
    }

    private static func value(statement: OpaquePointer?, column: Int32) -> MailIndexValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return MailIndexValue(kind: .integer(sqlite3_column_int64(statement, column)))
        case SQLITE_FLOAT:
            return MailIndexValue(kind: .double(sqlite3_column_double(statement, column)))
        case SQLITE_TEXT:
            let text = sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            return MailIndexValue(kind: .text(text))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let pointer = sqlite3_column_blob(statement, column) else {
                return MailIndexValue(kind: .blob(Data()))
            }
            return MailIndexValue(kind: .blob(Data(bytes: pointer, count: count)))
        default:
            return MailIndexValue(kind: .null)
        }
    }
}

/// A mailbox's special role, guessed from its name.
///
/// The Envelope index records a mailbox's URL and nothing about its role.
/// The guess below is the engine's fallback (see `MailMailboxRole.heuristic`),
/// so a mailbox the engine would call its inbox by name is the one the
/// native inbox view searches. Mailboxes Mail names differently, per account
/// settings the index does not carry, are missed.
enum MailMailboxRole: String, Sendable {
    case inbox
    case drafts
    case sent
    case junk
    case trash
    case archive
    case allMail = "all-mail"
    case outbox
    case sendLater = "send-later"
}

extension MailMailboxRole {
    /// The guessed role of a mailbox from its name and URL, if either names a special mailbox.
    ///
    /// Ported from MailCTL's `heuristic_role` and `HEURISTIC_ROLES`
    /// (mailctl/engine/accounts.py, Federico Viticci, MIT licensed): the last
    /// path component or the trailing two components, lowercased, match a role's
    /// aliases exactly. The engine first tries the roles Mail's account records
    /// name; Envelope does not read those, so only the heuristic lands here.
    /// A trailing `.mbox` (a file mailbox's folder suffix) is stripped first.
    static func heuristic(name: String?, url: String?) -> MailMailboxRole? {
        let last = name ?? url.flatMap { URL(string: $0)?.lastPathComponent }
        let lastLower = last.map { stripMboxSuffix($0).lowercased() }
        let tail: String? = url.flatMap(URL.init(string:)).map { url in
            url.pathComponents
                .suffix(2)
                .map { stripMboxSuffix($0) }
                .joined(separator: "/")
                .lowercased()
        }
        let candidates = Set([lastLower, tail].compactMap { $0 })
        for (role, aliases) in table where aliases.contains(where: candidates.contains) {
            return role
        }
        return nil
    }

    private static func stripMboxSuffix(_ component: String) -> String {
        guard component.lowercased().hasSuffix(".mbox") else { return component }
        return String(component.dropLast(5))
    }

    /// The engine's `HEURISTIC_ROLES`, in its order.
    private static let table: [(MailMailboxRole, [String])] = [
        (.inbox, ["inbox"]),
        (.drafts, ["drafts"]),
        (.sent, ["sent messages", "sent mail", "sent"]),
        (.junk, ["junk", "spam"]),
        (.trash, ["deleted messages", "trash"]),
        (.archive, ["archive"]),
        (.allMail, ["all mail", "[gmail]/all mail"]),
        (.outbox, ["outbox"]),
        (.sendLater, ["sendlater", "send later"]),
    ]
}
