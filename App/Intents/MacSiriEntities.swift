import AppIntents
import CoreSpotlight
import Foundation
import MCP
import OSLog

// Local Notes and Contacts indexed into Spotlight on macOS 27.3 so Siri can
// resolve notes and contacts directly and pass them to local tool intents.

@available(macOS 27.3, *)
struct LocalNoteEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Note",
        numericFormat: "\(placeholder: .int) notes"
    )
    static let defaultQuery = LocalNoteQuery()

    /// The note's UUID in Notes on this computer.
    var id: String

    @Property(
        title: "Title",
        description: "The note's title in Notes on this computer.",
        indexingKey: \.title
    )
    var title: String

    @Property(
        title: "Folder",
        description: "The Notes folder on this computer that holds the note, such as Recipes or Work."
    )
    var folder: String

    @Property(
        title: "Last Edited",
        description: "When the note was last changed on this computer, in the user's time zone.",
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
        DisplayRepresentation(title: "\(title)", subtitle: "\(folder.isEmpty ? "Notes" : folder)")
    }
}

@available(macOS 27.3, *)
struct LocalNoteQuery: IndexedEntityQuery {
    func entities(for identifiers: [String]) async throws -> [LocalNoteEntity] {
        await LocalEntityStore.shared.notes(identifiers)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await CSSearchableIndex.default().indexAppEntities(await LocalEntityStore.shared.notes(identifiers))
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await LocalEntityIndex.refresh(force: true)
    }
}

@available(macOS 27.3, *)
struct LocalContactEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Contact",
        numericFormat: "\(placeholder: .int) contacts"
    )
    static let defaultQuery = LocalContactQuery()

    /// The contact's identifier in Contacts on this computer.
    var id: String

    @Property(
        title: "Name",
        description: "The person's full name, as Contacts on this computer shows it.",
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
        DisplayRepresentation(title: "\(name)", subtitle: "\(organization.isEmpty ? "Contact" : organization)")
    }
}

@available(macOS 27.3, *)
struct LocalContactQuery: IndexedEntityQuery {
    func entities(for identifiers: [String]) async throws -> [LocalContactEntity] {
        await LocalEntityStore.shared.contacts(identifiers)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await CSSearchableIndex.default().indexAppEntities(await LocalEntityStore.shared.contacts(identifiers))
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await LocalEntityIndex.refresh(force: true)
    }
}

// MARK: - Local entity cache and Spotlight indexing

actor LocalEntityStore {
    static let shared = LocalEntityStore()

    private let url: URL
    private var cached: StoredMacEntities?

    init(url: URL? = nil) {
        self.url =
            url
            ?? URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "iMCP", directoryHint: .isDirectory)
            .appending(path: "LocalSiriEntities.json", directoryHint: .notDirectory)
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
            return StoredMacEntities()
        }
    }

    func save(_ entities: StoredMacEntities) throws {
        try JournalStorage.writeAtomicallyPrivate(try JSONEncoder().encode(entities), to: url)
        cached = entities
    }

    func clear() {
        try? FileManager.default.removeItem(at: url)
        cached = StoredMacEntities()
    }

    @available(macOS 27.3, *)
    func notes(_ ids: [String]) -> [LocalNoteEntity] {
        let byID = Dictionary(load().notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }.map(\.localEntity)
    }

    @available(macOS 27.3, *)
    func contacts(_ ids: [String]) -> [LocalContactEntity] {
        let byID = Dictionary(load().contacts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }.map(\.localEntity)
    }
}

extension StoredMacNote {
    @available(macOS 27.3, *)
    var localEntity: LocalNoteEntity { LocalNoteEntity(id: id, title: title, folder: folder, modified: modified) }
}

extension StoredMacContact {
    @available(macOS 27.3, *)
    var localEntity: LocalContactEntity {
        LocalContactEntity(
            id: id,
            name: name,
            organization: organization,
            phoneNumbers: phoneNumbers,
            emailAddresses: emailAddresses
        )
    }
}

enum LocalEntityIndex {
    static let log = Logger.service("siri.entities")
    static let maximumNotes = 1000
    static let refreshInterval: TimeInterval = 15 * 60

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

    static func refresh(force: Bool = false) async throws {
        guard #available(macOS 27.3, *) else { return }
        try await refreshGate.run {
            let held = await LocalEntityStore.shared.load()
            if !force, let refreshedAt = held.refreshedAt, Date().timeIntervalSince(refreshedAt) < refreshInterval {
                return
            }
            let start = Date()
            let fetched = try await LocalSiriBridge.shared.session(confirmed: false, timeout: .seconds(45)) { session in
                var notes: [StoredMacNote] = []
                var cursor: String?
                repeat {
                    var arguments: [String: Value] = ["limit": .int(100)]
                    if let cursor { arguments["cursor"] = .string(cursor) }
                    guard let page = try? await session.call("notes_fetch", arguments) else { break }
                    notes += MacEntityParsing.notes(in: page)
                    cursor = MacEntityParsing.nextCursor(in: page)
                } while cursor != nil && notes.count < maximumNotes
                let contactsPage = try? await session.call("contacts_list", [:])
                let contacts = contactsPage.map(MacEntityParsing.contacts(in:)) ?? held.contacts
                return StoredMacEntities(
                    notes: notes.isEmpty && !held.notes.isEmpty ? held.notes : Array(notes.prefix(maximumNotes)),
                    contacts: contacts,
                    refreshedAt: Date()
                )
            }
            try await apply(fetched, replacing: held)
            log.notice(
                "Indexed \(fetched.notes.count) notes and \(fetched.contacts.count) contacts in \(Date().timeIntervalSince(start), format: .fixed(precision: 1)) s"
            )
        }
    }

    @available(macOS 27.3, *)
    static func apply(_ fetched: StoredMacEntities, replacing held: StoredMacEntities) async throws {
        try await LocalEntityStore.shared.save(fetched)
        let index = CSSearchableIndex.default()
        let goneNotes = Set(held.notes.map(\.id)).subtracting(fetched.notes.map(\.id))
        let goneContacts = Set(held.contacts.map(\.id)).subtracting(fetched.contacts.map(\.id))
        if !goneNotes.isEmpty {
            try await index.deleteAppEntities(identifiedBy: Array(goneNotes), ofType: LocalNoteEntity.self)
        }
        if !goneContacts.isEmpty {
            try await index.deleteAppEntities(identifiedBy: Array(goneContacts), ofType: LocalContactEntity.self)
        }
        try await index.indexAppEntities(fetched.notes.map(\.localEntity))
        try await index.indexAppEntities(fetched.contacts.map(\.localEntity))
    }
}
