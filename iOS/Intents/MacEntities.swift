import AppIntents
import CoreSpotlight
import Foundation
import MCP
import OSLog

// Notes and contacts on the paired Mac, kept on this iPhone so Siri can find them itself.
// The phone copies each note's title, folder, and date, and each contact's name, company,
// phone numbers, and email addresses, into its Spotlight index; note text and other contact
// fields stay on the Mac. Siri finds an item in Spotlight and passes it to a tool that acts
// on it, such as Read Mac Note. Nothing here leaves this iPhone.

@available(iOS 27.3, *)
struct MacNoteEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Mac Note",
        numericFormat: "\(placeholder: .int) Mac notes"
    )
    static let defaultQuery = MacNoteQuery()

    /// The note's UUID in Notes on the Mac.
    var id: String

    @Property(
        title: "Title",
        description: "The note's title in Notes on the user's computer.",
        indexingKey: \.title
    )
    var title: String

    @Property(
        title: "Folder",
        description: "The Notes folder on the computer that holds the note, such as Recipes or Work."
    )
    var folder: String

    @Property(
        title: "Last Edited",
        description: "When the note was last changed on the computer, in the user's time zone.",
        indexingKey: \.contentModificationDate
    )
    var modified: Date?

    init(id: String, title: String, folder: String, modified: Date?) {
        self.id = id
        self.title = title
        self.folder = folder
        self.modified = modified
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(folder.isEmpty ? "Notes" : folder) on Mac")
    }
}

@available(iOS 27.3, *)
struct MacNoteQuery: IndexedEntityQuery {
    func entities(for identifiers: [String]) async throws -> [MacNoteEntity] {
        await MacEntityStore.shared.notes(identifiers)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await CSSearchableIndex.default().indexAppEntities(await MacEntityStore.shared.notes(identifiers))
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await MacEntityIndex.refresh(force: true)
    }
}

@available(iOS 27.3, *)
struct MacContactEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Mac Contact",
        numericFormat: "\(placeholder: .int) Mac contacts"
    )
    static let defaultQuery = MacContactQuery()

    /// The contact's identifier in Contacts on the Mac.
    var id: String

    @Property(
        title: "Name",
        description: "The person's full name, as Contacts on the user's computer shows it.",
        indexingKey: \.displayName
    )
    var name: String

    @Property(title: "Company", description: "Where the person works, if Contacts has it.")
    var organization: String

    @Property(
        title: "Phone Numbers",
        description: "The person's phone numbers, as written in Contacts, such as +1 802 555 0100.",
        indexingKey: \.phoneNumbers
    )
    var phoneNumbers: [String]

    @Property(
        title: "Email Addresses",
        description: "The person's email addresses.",
        indexingKey: \.emailAddresses
    )
    var emailAddresses: [String]

    init(id: String, name: String, organization: String, phoneNumbers: [String], emailAddresses: [String]) {
        self.id = id
        self.name = name
        self.organization = organization
        self.phoneNumbers = phoneNumbers
        self.emailAddresses = emailAddresses
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(organization.isEmpty ? "Contact" : organization) on Mac")
    }
}

@available(iOS 27.3, *)
struct MacContactQuery: IndexedEntityQuery {
    func entities(for identifiers: [String]) async throws -> [MacContactEntity] {
        await MacEntityStore.shared.contacts(identifiers)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await CSSearchableIndex.default().indexAppEntities(await MacEntityStore.shared.contacts(identifiers))
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await MacEntityIndex.refresh(force: true)
    }
}

// MARK: - What the phone keeps

/// The Mac's notes and contacts as last copied, in the app's own Application Support folder.
actor MacEntityStore {
    static let shared = MacEntityStore()

    private let url: URL
    private var cached: StoredMacEntities?

    init(url: URL? = nil) {
        self.url =
            url
            ?? URL.applicationSupportDirectory.appending(path: "MacEntities.json", directoryHint: .notDirectory)
    }

    func load() -> StoredMacEntities {
        if let cached { return cached }
        do {
            let data = try Data(contentsOf: url)
            let stored = (try? JSONDecoder().decode(StoredMacEntities.self, from: data)) ?? StoredMacEntities()
            cached = stored
            return stored
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let empty = StoredMacEntities()
            cached = empty
            return empty
        } catch {
            // File may be temporarily inaccessible while the device is locked (.completeFileProtection);
            // do not poison the cache with an empty snapshot.
            return StoredMacEntities()
        }
    }

    func save(_ entities: StoredMacEntities) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(entities).write(to: url, options: [.atomic, .completeFileProtection])
        cached = entities
    }

    func clear() {
        try? FileManager.default.removeItem(at: url)
        cached = StoredMacEntities()
    }

    @available(iOS 27.3, *)
    func notes(_ ids: [String]) -> [MacNoteEntity] {
        let byID = Dictionary(load().notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }.map(\.entity)
    }

    @available(iOS 27.3, *)
    func contacts(_ ids: [String]) -> [MacContactEntity] {
        let byID = Dictionary(load().contacts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }.map(\.entity)
    }
}

extension StoredMacNote {
    @available(iOS 27.3, *)
    var entity: MacNoteEntity { MacNoteEntity(id: id, title: title, folder: folder, modified: modified) }
}

extension StoredMacContact {
    @available(iOS 27.3, *)
    var entity: MacContactEntity {
        MacContactEntity(
            id: id,
            name: name,
            organization: organization,
            phoneNumbers: phoneNumbers,
            emailAddresses: emailAddresses
        )
    }
}

/// Keeps the phone's copy of the Mac's notes and contacts, and its Spotlight index, current.
enum MacEntityIndex {
    static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "mac-entities")

    /// Whether the person lets the phone keep this copy. On until they turn it off.
    static let enabledKey = "macEntityIndexEnabled"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// The most recent notes the phone copies.
    static let maximumNotes = 1000
    /// How long a copy stays current before the next refresh fetches again.
    static let refreshInterval: TimeInterval = 15 * 60

    /// Serializes concurrent Spotlight refreshes so overlapping triggers share one session.
    private actor RefreshGate {
        private var inFlight: Task<Void, Error>?

        func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
            if let existing = inFlight {
                return try await existing.value
            }
            let task = Task { try await work() }
            inFlight = task
            defer { inFlight = nil }
            try await task.value
        }
    }

    private static let refreshGate = RefreshGate()

    /// Copies the Mac's notes and contacts and reindexes them. Without `force`, it does nothing
    /// when the last copy is recent. A failure keeps the previous copy.
    static func refresh(force: Bool = false) async throws {
        guard #available(iOS 27.3, *) else { return }
        guard isEnabled, PhoneCredentials.load() != nil || MacEndpoint.load() != nil else { return }
        try await refreshGate.run {
            let held = await MacEntityStore.shared.load()
            if !force, let refreshedAt = held.refreshedAt, Date().timeIntervalSince(refreshedAt) < refreshInterval {
                return
            }
            let start = Date()
            let fetched = try await MacMCPClient.session(timeout: .seconds(60)) { session in
                var notes: [StoredMacNote] = []
                var cursor: String?
                repeat {
                    var arguments: [String: Value] = ["limit": .int(100)]
                    if let cursor { arguments["cursor"] = .string(cursor) }
                    let page = try await session.call("notes_fetch", arguments)
                    notes += MacEntityParsing.notes(in: page)
                    cursor = MacEntityParsing.nextCursor(in: page)
                } while cursor != nil && notes.count < maximumNotes
                let contacts = MacEntityParsing.contacts(in: try await session.call("contacts_list", [:]))
                return StoredMacEntities(
                    notes: Array(notes.prefix(maximumNotes)),
                    contacts: contacts,
                    refreshedAt: Date()
                )
            }
            try await apply(fetched, replacing: held)
            log.notice(
                "Copied \(fetched.notes.count) Mac notes and \(fetched.contacts.count) contacts in \(Date().timeIntervalSince(start), format: .fixed(precision: 1)) s"
            )
        }
    }

    /// Saves the copy and brings Spotlight in line with it.
    @available(iOS 27.3, *)
    static func apply(_ fetched: StoredMacEntities, replacing held: StoredMacEntities) async throws {
        try await MacEntityStore.shared.save(fetched)
        let index = CSSearchableIndex.default()
        let goneNotes = Set(held.notes.map(\.id)).subtracting(fetched.notes.map(\.id))
        let goneContacts = Set(held.contacts.map(\.id)).subtracting(fetched.contacts.map(\.id))
        if !goneNotes.isEmpty {
            try await index.deleteAppEntities(identifiedBy: Array(goneNotes), ofType: MacNoteEntity.self)
        }
        if !goneContacts.isEmpty {
            try await index.deleteAppEntities(identifiedBy: Array(goneContacts), ofType: MacContactEntity.self)
        }
        try await index.indexAppEntities(fetched.notes.map(\.entity))
        try await index.indexAppEntities(fetched.contacts.map(\.entity))
    }

    /// Removes the copy and its Spotlight entries, as when the person turns indexing off or unpairs.
    static func removeAll() async {
        await MacEntityStore.shared.clear()
        guard #available(iOS 27.3, *) else { return }
        let index = CSSearchableIndex.default()
        try? await index.deleteAppEntities(ofType: MacNoteEntity.self)
        try? await index.deleteAppEntities(ofType: MacContactEntity.self)
    }
}
