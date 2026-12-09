import Envelope
import Foundation
import SQLite3
import XCTest

// MARK: - Synthetic Mail store builder

/// An account in the synthetic store: an id (the mailbox URL host and the
/// `.mbox` folder name) and the email `mail_accounts_list` reports for it.
struct MailFixtureAccount {
    var id: String
    var email: String
}

/// A mailbox row. Its URL is `imap://<accountID>/<name>`, as Mail records it
/// (each path segment percent-encoded), unless `fileBacked` records the
/// `file://` URL of its `.mbox` folder under the store version directory,
/// as Mail records an On My Mac mailbox. The stored counts are the values
/// Mail maintains on the row itself; nil stores NULL, as an index that
/// records no counts does.
struct MailFixtureMailbox {
    var rowID: Int64
    var name: String
    var accountID: String
    var totalCount: Int64? = nil
    var unreadCount: Int64? = nil
    var deletedCount: Int64? = nil
    var unseenCount: Int64? = nil
    var fileBacked: Bool = false
}

/// One Accounts4 account record for the synthetic Accounts4 builder: the
/// description and username the name/address inheritance reads, the type
/// identifier, the dataclass Mail properties (role names are the engine's
/// `*MailboxName` keys), and the identity email and aliases.
struct MailFixtureAccountRecord {
    var id: String
    var name: String? = nil
    var username: String? = nil
    var type: String = "com.apple.account.IMAP"
    var dataclassMail: [String: Any]? = nil
    var identityEmail: String? = nil
    var aliases: [String] = []
}

/// One index attachment row (`attachments`): the part id the merge joins on,
/// its file name, and optionally the bytes Mail saved beside the message.
struct MailFixtureAttachment {
    var attachmentID: String
    var name: String? = nil
    var storedData: Data? = nil
    var storedFileName: String? = nil
}

/// A generated summary to store as a plist blob behind `generated_summaries`.
struct MailFixtureSummary {
    var topLine: String
    var synopsis: String
}

/// One message across every table the readers consult: the Envelope row
/// (`messages` with its subject/address/preview joins), the `message_global_data`
/// row (category, follow-up, summary reference, Message-ID header), index
/// attachment rows, label memberships, and optionally the `.emlx` file itself.
/// Dates are ordinary `Date`s; the builder stores Unix seconds, as Mail does.
struct MailFixtureMessage {
    var rowID: Int64
    var mailboxRowID: Int64
    var subject: String
    var sender: String
    var date: Date
    var isRead: Bool = false
    var messageIDHash: String? = nil
    var messageIDHeader: String? = nil
    var flagged: Bool = false
    var flagColor: Int64? = nil
    var flags: Int64? = nil
    var isUrgent: Bool = false
    var deleted: Bool = false
    var conversationID: Int64? = nil
    var globalMessageID: Int64? = nil
    var dateSent: Date? = nil
    var displayDate: Date? = nil
    var previewText: String? = nil
    var unsubscribeType: Int64? = nil
    var modelCategory: Int64? = nil
    var modelSubcategory: Int64? = nil
    var categoryIsTemporary: Bool? = nil
    var categoryModelVersion: Int64? = nil
    var modelHighImpact: Bool? = nil
    var summary: MailFixtureSummary? = nil
    var followUpStart: Date? = nil
    var followUpEnd: Date? = nil
    var readLaterDate: Date? = nil
    var sendLaterDate: Date? = nil
    var labels: [Int64] = []
    var attachments: [MailFixtureAttachment] = []
    var mime: String? = nil
    var isPartial: Bool = false
}

/// A synthetic Mail folder: a `V10` store whose `Envelope Index` carries the
/// full Tier B columns (flagged/flag colour, urgent, conversation, deleted,
/// `message_global_data` categories/follow-up/summaries), an `attachments`
/// table, `properties` with the store UUID, `.mbox` trees with `.emlx` files,
/// and separately stored attachment files where the locator looks for them.
///
/// WAL journaling with checkpoints off, as in the older synthesizer in
/// `MailTests`: rows stay in the write-ahead log while the writer is open.
/// Deinitialization closes the writer and removes the folder.
final class MailFixtureStore {
    struct Failure: Error {
        let message: String
    }

    /// The store UUID recorded in `properties`, and the folder separately
    /// stored attachment files live under.
    static let storeUUID = "5EED5EED-0000-4000-8000-0000000000AA"

    let root: URL
    private var writer: OpaquePointer?

    /// The store directory, `V10` under the Mail folder.
    var version: URL { root.appendingPathComponent("V10") }
    /// The MailData folder of this store.
    var mailData: URL { version.appendingPathComponent("MailData") }

    private init(root: URL, writer: OpaquePointer?) {
        self.root = root
        self.writer = writer
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// A service that reads this fixture through the real `MailService` tools.
    func service() -> MailService {
        MailService(mailDirectoryURL: root)
    }

    /// Builds a store with the given accounts, mailboxes, and messages.
    ///
    /// Every message gets a `message_global_data` row (pk `10000 + rowID`
    /// unless `globalMessageID` overrides it), even when all its fields are
    /// null, so category queries see it as uncategorized rather than absent.
    static func makeStore(
        accounts: [MailFixtureAccount],
        mailboxes: [MailFixtureMailbox],
        messages: [MailFixtureMessage]
    ) throws -> MailFixtureStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-mail-fixture-\(UUID().uuidString)")
        let fixture = MailFixtureStore(root: root, writer: nil)
        do {
            let mailData = fixture.mailData
            try FileManager.default.createDirectory(
                at: mailData.appendingPathComponent("Signatures"),
                withIntermediateDirectories: true
            )
            var accountMap: [String: Any] = [:]
            for account in accounts {
                let encoded = account.email.replacingOccurrences(of: "@", with: "%40")
                accountMap[account.id] = ["AccountURL": "imap://\(encoded)@imap.example.com"]
            }
            try PropertyListSerialization.data(fromPropertyList: accountMap, format: .xml, options: 0)
                .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

            var writer: OpaquePointer?
            guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
                throw Failure(message: "The synthetic Envelope Index could not be created.")
            }
            fixture.writer = writer
            try fixture.execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            try fixture.execute(schemaSQL)
            try fixture.insert(
                "INSERT INTO properties VALUES ('UUID', ?)",
                [.text(storeUUID)]
            )
            let mailboxByRow = Dictionary(mailboxes.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
            for mailbox in mailboxes {
                let encodedName = mailbox.name.split(separator: "/")
                    .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                    .joined(separator: "/")
                let mailboxURL: String
                if mailbox.fileBacked {
                    mailboxURL = fixture.mboxURL(accountID: mailbox.accountID, name: mailbox.name).absoluteString
                } else {
                    mailboxURL = "imap://\(mailbox.accountID)/\(encodedName)"
                }
                try fixture.insert(
                    "INSERT INTO mailboxes VALUES (?, ?, ?, ?, ?, ?)",
                    [
                        .int(mailbox.rowID), .text(mailboxURL),
                        .intOrNull(mailbox.totalCount), .intOrNull(mailbox.unreadCount),
                        .intOrNull(mailbox.deletedCount), .intOrNull(mailbox.unseenCount),
                    ]
                )
                let mbox = fixture.mboxURL(accountID: mailbox.accountID, name: mailbox.name)
                try FileManager.default.createDirectory(
                    at: mbox.appendingPathComponent("Data/Messages"),
                    withIntermediateDirectories: true
                )
            }
            for message in messages {
                guard let mailbox = mailboxByRow[message.mailboxRowID] else {
                    throw Failure(message: "Message \(message.rowID) names no mailbox row \(message.mailboxRowID).")
                }
                try fixture.insertMessage(message, mailbox: mailbox)
            }
        } catch {
            sqlite3_close(fixture.writer)
            fixture.writer = nil
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        return fixture
    }

    /// Writes one property list under `MailData`, for plist-backed tools.
    func writePlist(_ name: String, _ object: Any) throws {
        let url = mailData.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: url)
    }

    /// Writes one mailbox's Info.plist (MailboxID and MailboxName), as Mail
    /// leaves beside the mailbox folder, for the tree listing.
    func writeInfoPlist(accountID: String, mailboxName: String, mailboxID: Int64, displayName: String) throws {
        let url = mboxURL(accountID: accountID, name: mailboxName).appendingPathComponent("Info.plist")
        let info: [String: Any] = ["MailboxID": NSNumber(value: mailboxID), "MailboxName": displayName]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: url)
    }

    /// A service granting this fixture's synthetic Accounts folder, for the
    /// Accounts4-backed reads.
    func grantedService(accountsFolder: URL, records: [MailFixtureAccountRecord]) throws -> MailService {
        try writeAccountsDB(at: accountsFolder, records: records)
        try FileManager.default.createDirectory(at: accountsFolder, withIntermediateDirectories: true)
        let suite = "imcp-mail-fixture-accounts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let grant = MailAccountsGrant(defaults: defaults, expectedFolder: accountsFolder)
        try grant.storeGrant(for: accountsFolder)
        return MailService(mailDirectoryURL: root, accountsGrant: grant)
    }

    /// Builds a synthetic Accounts4.sqlite in the folder: one type row per
    /// distinct type identifier, one account row per record (dataclass
    /// archived under `com.apple.Dataclass.Mail`), and identity email /
    /// alias properties where the record names them.
    func writeAccountsDB(at folder: URL, records: [MailFixtureAccountRecord]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dbURL = folder.appendingPathComponent("Accounts4.sqlite")
        var connection: OpaquePointer?
        guard sqlite3_open(dbURL.path, &connection) == SQLITE_OK else {
            throw Failure(message: "Accounts4 could not be created.")
        }
        defer { sqlite3_close(connection) }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        func bind(_ sql: String, _ values: [Binding]) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                switch value {
                case .null: sqlite3_bind_null(statement, index)
                case .int(let number): sqlite3_bind_int64(statement, index, number)
                case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
                case .blob(let data):
                    _ = data.withUnsafeBytes {
                        sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient)
                    }
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        try exec(
            """
            CREATE TABLE ZACCOUNTTYPE (Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER VARCHAR);
            CREATE TABLE ZACCOUNT (Z_PK INTEGER PRIMARY KEY, ZACCOUNTTYPE INTEGER, ZPARENTACCOUNT INTEGER, \
            ZACCOUNTDESCRIPTION VARCHAR, ZIDENTIFIER VARCHAR, ZUSERNAME VARCHAR, ZDATACLASSPROPERTIES BLOB);
            CREATE TABLE ZACCOUNTPROPERTY (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZKEY VARCHAR, ZVALUE BLOB);
            """
        )
        var typePKByIdentifier: [String: Int64] = [:]
        for record in records where typePKByIdentifier[record.type] == nil {
            let pk = Int64(typePKByIdentifier.count + 1)
            typePKByIdentifier[record.type] = pk
            try bind(
                "INSERT INTO ZACCOUNTTYPE VALUES (?, ?)",
                [.int(pk), .text(record.type)]
            )
        }
        for (index, record) in records.enumerated() {
            let pk = Int64(index + 1)
            var dataclassBlob: Data?
            if let dataclassMail = record.dataclassMail {
                let wrapped: NSDictionary = ["com.apple.Dataclass.Mail": NSDictionary(dictionary: dataclassMail)]
                dataclassBlob = try NSKeyedArchiver.archivedData(withRootObject: wrapped, requiringSecureCoding: false)
            }
            try bind(
                "INSERT INTO ZACCOUNT VALUES (?, ?, NULL, ?, ?, ?, ?)",
                [
                    .int(pk), .int(typePKByIdentifier[record.type] ?? 1),
                    .textOrNull(record.name), .text(record.id), .textOrNull(record.username),
                    dataclassBlob.map(Binding.blob) ?? .null,
                ]
            )
            var propertyPK = pk * 100
            func archive(_ object: Any) throws -> Data {
                try NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: false)
            }
            if let identityEmail = record.identityEmail {
                propertyPK += 1
                try bind(
                    "INSERT INTO ZACCOUNTPROPERTY VALUES (?, ?, 'IdentityEmailAddress', ?)",
                    [.int(propertyPK), .int(pk), .blob(try archive(identityEmail))]
                )
            }
            if !record.aliases.isEmpty {
                propertyPK += 1
                try bind(
                    "INSERT INTO ZACCOUNTPROPERTY VALUES (?, ?, 'EmailAliases', ?)",
                    [.int(propertyPK), .int(pk), .blob(try archive(record.aliases as NSArray))]
                )
            }
        }
    }

    // MARK: Layout

    /// The `.mbox` folder a mailbox name maps to under its account folder,
    /// with `/` in the name nesting, as Mail lays it out.
    func mboxURL(accountID: String, name: String) -> URL {
        var url = version.appendingPathComponent(accountID)
        for segment in name.split(separator: "/") {
            url = url.appendingPathComponent("\(segment).mbox")
        }
        return url
    }

    /// The file Mail saves for one separately stored part: under the store
    /// UUID folder, the reversed digit folders of `rowID / 1000`, then
    /// `Attachments/<rowID>/<attachmentID>/<file name>`.
    private func storedAttachmentURL(
        mailbox: MailFixtureMailbox,
        rowID: Int64,
        attachment: MailFixtureAttachment
    ) -> URL {
        var url = mboxURL(accountID: mailbox.accountID, name: mailbox.name)
            .appendingPathComponent(Self.storeUUID)
            .appendingPathComponent("Data")
        let reduced = rowID / 1000
        if reduced > 0 {
            for digit in String(reduced).reversed() {
                url = url.appendingPathComponent(String(digit))
            }
        }
        let fileName = attachment.storedFileName ?? attachment.name ?? attachment.attachmentID
        return url.appendingPathComponent("Attachments/\(rowID)/\(attachment.attachmentID)/\(fileName)")
    }

    // MARK: Rows

    private func insertMessage(
        _ message: MailFixtureMessage,
        mailbox: MailFixtureMailbox
    ) throws {
        let globalID = message.globalMessageID ?? (10_000 + message.rowID)
        let hash = message.messageIDHash ?? "message-\(message.rowID)@example.com"
        let flags = message.flags ?? defaultFlags(message)
        try insert(
            "INSERT INTO subjects VALUES (?, ?)",
            [.int(message.rowID), .text(message.subject)]
        )
        try insert(
            "INSERT INTO addresses VALUES (?, ?, NULL)",
            [.int(message.rowID), .text(message.sender)]
        )
        if let preview = message.previewText {
            try insert("INSERT INTO summaries VALUES (?, ?)", [.int(message.rowID), .text(preview)])
        }
        try insert(
            """
            INSERT INTO messages (ROWID, mailbox, subject, sender, date_received, read, message_id,
                global_message_id, conversation_id, flagged, flags, flag_color, is_urgent, deleted,
                unsubscribe_type, date_sent, display_date, summary)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .int(message.rowID), .int(message.mailboxRowID), .int(message.rowID), .int(message.rowID),
                .int(Int64(message.date.timeIntervalSince1970)), .int(message.isRead ? 1 : 0), .text(hash),
                .int(globalID), .intOrNull(message.conversationID), .int(message.flagged ? 1 : 0),
                .int(flags), .intOrNull(message.flagColor), .int(message.isUrgent ? 1 : 0),
                .int(message.deleted ? 1 : 0), .intOrNull(message.unsubscribeType),
                .intOrNull(message.dateSent), .intOrNull(message.displayDate),
                .intOrNull(message.previewText.map { _ in message.rowID }),
            ]
        )
        var summaryBlob: Data?
        if let summary = message.summary {
            let plist: [String: Any] = [
                "generatedSummary.topLine": summary.topLine,
                "generatedSummary.synopsis": summary.synopsis,
            ]
            summaryBlob = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        }
        if let summaryBlob {
            try insert("INSERT INTO generated_summaries VALUES (?, ?)", [.int(message.rowID), .blob(summaryBlob)])
        }
        try insert(
            """
            INSERT INTO message_global_data (ROWID, model_category, model_subcategory, category_is_temporary,
                category_model_version, model_high_impact, generated_summary, follow_up_start_date,
                follow_up_end_date, read_later_date, send_later_date, message_id_header)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .int(globalID), .intOrNull(message.modelCategory), .intOrNull(message.modelSubcategory),
                .intOrNull(message.categoryIsTemporary), .intOrNull(message.categoryModelVersion),
                .intOrNull(message.modelHighImpact), .intOrNull(message.summary.map { _ in message.rowID }),
                .intOrNull(message.followUpStart), .intOrNull(message.followUpEnd),
                .intOrNull(message.readLaterDate), .intOrNull(message.sendLaterDate),
                .textOrNull(message.messageIDHeader),
            ]
        )
        for label in message.labels {
            try insert(
                "INSERT INTO labels VALUES (?, ?)",
                [.int(message.rowID), .int(label)]
            )
        }
        for attachment in message.attachments {
            try insert(
                "INSERT INTO attachments VALUES (?, ?, ?, ?)",
                [
                    .int(attachmentRowID(message: message.rowID, attachmentID: attachment.attachmentID)),
                    .int(message.rowID), .text(attachment.attachmentID), .textOrNull(attachment.name),
                ]
            )
            if let data = attachment.storedData {
                let url = storedAttachmentURL(mailbox: mailbox, rowID: message.rowID, attachment: attachment)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url)
            }
        }
        if let mime = message.mime {
            let payload = Data(mime.utf8)
            let data =
                Data("\(payload.count)\n".utf8) + payload
                + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
            let name = message.isPartial ? "\(message.rowID).partial.emlx" : "\(message.rowID).emlx"
            let mbox = mboxURL(accountID: mailbox.accountID, name: mailbox.name)
            try data.write(to: mbox.appendingPathComponent("Data/Messages/\(name)"))
        }
    }

    /// The flags bitfield: bit 0 read, bit 4 flagged, attachment count in bits 10–15.
    private func defaultFlags(_ message: MailFixtureMessage) -> Int64 {
        var flags: Int64 = 0
        if message.isRead { flags |= 1 }
        if message.flagged { flags |= 1 << 4 }
        flags |= Int64(message.attachments.count) << 10
        return flags
    }

    /// A deterministic attachments-table row id from the message and part ids.
    private func attachmentRowID(message: Int64, attachmentID: String) -> Int64 {
        var hash: Int64 = message * 1_000_003
        for scalar in attachmentID.unicodeScalars {
            hash = hash &* 31 &+ Int64(scalar.value)
        }
        return 500_000 + (hash & 0xFFFF_FFFF)
    }

    // MARK: SQLite plumbing

    private enum Binding {
        case null
        case int(Int64)
        case text(String)
        case blob(Data)

        static func textOrNull(_ value: String?) -> Self { value.map(Self.text) ?? .null }
        static func intOrNull(_ value: Int64?) -> Self { value.map(Self.int) ?? .null }
        static func intOrNull(_ value: Bool?) -> Self { value.map { Self.int($0 ? 1 : 0) } ?? .null }
        static func intOrNull(_ value: Date?) -> Self {
            value.map { Self.int(Int64($0.timeIntervalSince1970)) } ?? .null
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    private func insert(_ sql: String, _ bindings: [Binding]) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(writer, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .null: sqlite3_bind_null(statement, index)
            case .int(let value): sqlite3_bind_int64(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, transient)
            case .blob(let value):
                _ = value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(value.count), transient)
                }
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    /// The Envelope Index tables, with every optional column the Tier B
    /// readers probe for, so one fixture can serve every direct-index tool.
    private static var schemaSQL: String {
        """
        CREATE TABLE messages (
            ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER,
            date_received INTEGER, read INTEGER, message_id TEXT,
            global_message_id INTEGER, conversation_id INTEGER, flagged INTEGER, flags INTEGER,
            flag_color INTEGER, is_urgent INTEGER, deleted INTEGER, unsubscribe_type INTEGER,
            date_sent INTEGER, display_date INTEGER, summary INTEGER, size INTEGER, type INTEGER,
            subject_prefix TEXT, remote_id TEXT, document_id BLOB
        );
        CREATE TABLE mailboxes (
            ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER,
            deleted_count INTEGER, unseen_count INTEGER
        );
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
        CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
        CREATE TABLE message_global_data (
            ROWID INTEGER PRIMARY KEY, model_category INTEGER, model_subcategory INTEGER,
            category_is_temporary INTEGER, category_model_version INTEGER, model_high_impact INTEGER,
            generated_summary INTEGER, follow_up_start_date INTEGER, follow_up_end_date INTEGER,
            read_later_date INTEGER, send_later_date INTEGER, message_id_header TEXT
        );
        CREATE TABLE generated_summaries (ROWID INTEGER PRIMARY KEY, summary BLOB);
        CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, message INTEGER, attachment_id TEXT, name TEXT);
        CREATE TABLE properties (key TEXT, value TEXT);
        """
    }
}

// MARK: - Integration tests over the fixture

/// The direct-index and attachment tools end to end over a synthetic store
/// with the full Tier B schema, through the real `MailService`.
final class MailFixtureIntegrationTests: XCTestCase {
    private var fixture: MailFixtureStore!
    private var service: MailService!

    static let accountID = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    override func setUpWithError() throws {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso)!
        }
        fixture = try MailFixtureStore.makeStore(
            accounts: [MailFixtureAccount(id: Self.accountID, email: "alice@example.com")],
            mailboxes: [
                MailFixtureMailbox(rowID: 1, name: "INBOX", accountID: Self.accountID),
                MailFixtureMailbox(rowID: 2, name: "Archive", accountID: Self.accountID),
            ],
            messages: [
                MailFixtureMessage(
                    rowID: 1,
                    mailboxRowID: 1,
                    subject: "Quarterly budget",
                    sender: "alice@example.com",
                    date: date("2026-01-15T09:00:00Z"),
                    messageIDHeader: "<message-1@example.com>",
                    flagged: true,
                    flagColor: 1,
                    conversationID: 100,
                    modelCategory: 0,
                    modelSubcategory: 1,
                    summary: MailFixtureSummary(topLine: "Budget top line", synopsis: "Budget synopsis"),
                    attachments: [MailFixtureAttachment(attachmentID: "2", name: "budget.csv")],
                    mime: """
                        Message-ID: <message-1@example.com>
                        From: alice@example.com
                        Subject: Quarterly budget
                        MIME-Version: 1.0
                        Content-Type: multipart/mixed; boundary=b

                        --b
                        Content-Type: text/plain; charset=utf-8

                        The draft budget is attached.
                        --b
                        Content-Type: text/csv
                        Content-Disposition: attachment; filename="budget.csv"

                        item,amount
                        --b--
                        """
                ),
                MailFixtureMessage(
                    rowID: 2,
                    mailboxRowID: 1,
                    subject: "Lunch plans",
                    sender: "bob@example.com",
                    date: date("2026-01-15T12:00:00Z"),
                    isRead: true,
                    messageIDHeader: "<message-2@example.com>",
                    flagged: true,
                    flagColor: 5,
                    conversationID: 100,
                    modelCategory: 2,
                    modelSubcategory: 5
                ),
                MailFixtureMessage(
                    rowID: 3,
                    mailboxRowID: 1,
                    subject: "Budget follow-up",
                    sender: "alice@example.com",
                    date: date("2026-01-16T09:00:00Z"),
                    messageIDHeader: "<message-3@example.com>",
                    isUrgent: true,
                    conversationID: 200,
                    modelCategory: 0,
                    modelSubcategory: 1,
                    modelHighImpact: true,
                    summary: MailFixtureSummary(topLine: "Follow-up top line", synopsis: "Follow-up synopsis"),
                    followUpStart: date("2026-01-20T09:00:00Z"),
                    followUpEnd: date("2026-01-22T09:00:00Z")
                ),
                MailFixtureMessage(
                    rowID: 4,
                    mailboxRowID: 2,
                    subject: "Old receipt",
                    sender: "carol@example.com",
                    date: date("2025-12-01T00:00:00Z"),
                    isRead: true,
                    conversationID: 300,
                    modelCategory: 1,
                    modelSubcategory: 4,
                    categoryIsTemporary: true
                ),
                MailFixtureMessage(
                    rowID: 5,
                    mailboxRowID: 1,
                    subject: "Stored report",
                    sender: "dave@example.com",
                    date: date("2026-01-16T12:00:00Z"),
                    messageIDHeader: "<message-5@example.com>",
                    conversationID: 200,
                    modelCategory: 3,
                    modelSubcategory: 2,
                    attachments: [
                        MailFixtureAttachment(
                            attachmentID: "2",
                            name: "budget.pdf",
                            storedData: Data("PDF-BYTES-123".utf8)
                        )
                    ],
                    mime: """
                        Message-ID: <message-5@example.com>
                        From: dave@example.com
                        Subject: Stored report
                        MIME-Version: 1.0
                        Content-Type: multipart/mixed; boundary=b

                        --b
                        Content-Type: text/plain; charset=utf-8

                        Report attached separately.
                        --b
                        Content-Type: application/pdf; name=budget.pdf
                        Content-Disposition: attachment; filename=budget.pdf
                        X-Apple-Content-Length: 13

                        --b--
                        """,
                    isPartial: true
                ),
                MailFixtureMessage(
                    rowID: 6,
                    mailboxRowID: 1,
                    subject: "Uncategorized note",
                    sender: "erin@example.com",
                    date: date("2026-01-14T09:00:00Z"),
                    isRead: true
                ),
            ]
        )
        service = fixture.service()
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testFlaggedColorFilterAndUrgentFollowUpLists() async throws {
        let all = try await call("mail_messages_flagged")
        XCTAssertEqual(rowIDs(all), [2, 1])
        let red = try XCTUnwrap(all.objectValue?["itemListElement"]?.arrayValue?.last?.objectValue)
        XCTAssertEqual(red["flagColor"]?.objectValue?["name"], "red")
        XCTAssertEqual(red["flagColor"]?.objectValue?["code"], .int(1))
        XCTAssertEqual(red["conversationId"], .int(100))
        XCTAssertEqual(red["threadRef"], "conv:100")

        let byColor = try await call("mail_messages_flagged", ["color": "blue"])
        XCTAssertEqual(rowIDs(byColor), [2])
        let byNumber = try await call("mail_messages_flagged", ["color": "1"])
        XCTAssertEqual(rowIDs(byNumber), [1])

        let urgent = try await call("mail_messages_urgent")
        XCTAssertEqual(rowIDs(urgent), [3])
        let urgentRow = try XCTUnwrap(urgent.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(urgentRow["timeSensitive"], .bool(true))
        XCTAssertEqual(urgentRow["primaryReason"], "category")

        let followUp = try await call("mail_messages_follow_up")
        XCTAssertEqual(rowIDs(followUp), [3])
        let window = try XCTUnwrap(
            followUp.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["followUp"]?.objectValue
        )
        XCTAssertEqual(window["start"], "2026-01-20T09:00:00Z")
        XCTAssertEqual(window["end"], "2026-01-22T09:00:00Z")
    }

    func testThreadGroupingAndThreadTool() async throws {
        let grouped = try await call("mail_messages_flagged", ["threads": true])
        XCTAssertEqual(grouped.objectValue?["count"], .int(1))
        let threads = try XCTUnwrap(grouped.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(threads.count, 1)
        let thread = try XCTUnwrap(threads.first?.objectValue)
        XCTAssertEqual(thread["conversationId"], .int(100))
        XCTAssertEqual(thread["count"], .int(2))
        XCTAssertEqual(thread["unreadCount"], .int(1))
        XCTAssertEqual(thread["flaggedCount"], .int(2))
        let participants = (thread["participants"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["email"]?.stringValue
        }
        XCTAssertEqual(Set(participants), ["alice@example.com", "bob@example.com"])

        let byRef = try await call("mail_thread", ["id": "conv:100"])
        let refMessages = (byRef.objectValue?["messages"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue
        }
        XCTAssertEqual(Set(refMessages), ["V10:1:1", "V10:1:2"])

        let byMessage = try await call("mail_thread", ["id": "V10:1:2"])
        XCTAssertEqual(byMessage.objectValue?["conversationId"], .int(100))
        XCTAssertEqual(byMessage.objectValue?["count"], .int(2))
    }

    func testCategoryCountsRollUpInboxScope() async throws {
        let result = try await call("mail_categories")
        XCTAssertEqual(result.objectValue?["total"], .int(5))
        XCTAssertEqual(result.objectValue?["uncategorized"], .int(1))
        let categories = try XCTUnwrap(result.objectValue?["categories"]?.arrayValue)
        let byType: [String: [String: Value]] = Dictionary(
            categories.compactMap { entry in entry.objectValue.map { ($0["type"]?.stringValue ?? "", $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(byType["primary"]?["count"], .int(2))
        XCTAssertEqual(byType["primary"]?["highImpact"], .int(1))
        XCTAssertEqual(byType["updates"]?["count"], .int(1))
        XCTAssertEqual(byType["promotions"]?["count"], .int(1))
        XCTAssertNil(byType["transactions"])

        let widened = try await call("mail_categories", ["all_mailboxes": true])
        XCTAssertEqual(widened.objectValue?["total"], .int(6))
    }

    func testAttachmentFetchFromEmlxPartAndStoredFile() async throws {
        let listed = try await call("mail_messages_attachments", ["id": "V10:1:1"])
        let inline = try XCTUnwrap(listed.objectValue?["attachment"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(inline["partId"], "2")
        XCTAssertEqual(inline["name"], "budget.csv")
        XCTAssertEqual(inline["isStoredSeparately"], .bool(false))

        let fetched = try await call("mail_attachment_fetch", ["id": "V10:1:1", "part": "2"])
        XCTAssertEqual(fetched.objectValue?["status"], "ok")
        XCTAssertEqual(fetched.objectValue?["availability"], "available")
        let attachment = try XCTUnwrap(fetched.objectValue?["attachment"]?.objectValue)
        XCTAssertEqual(attachment["name"], "budget.csv")
        let inlineData = try XCTUnwrap(attachment["content"]?.stringValue).dataDecodedBase64()
        XCTAssertEqual(String(decoding: inlineData, as: UTF8.self), "item,amount")

        let storedList = try await call("mail_messages_attachments", ["id": "V10:1:5"])
        let storedRows = try XCTUnwrap(storedList.objectValue?["attachment"]?.arrayValue)
        XCTAssertTrue(storedRows.contains { $0.objectValue?["name"] == .string("budget.pdf") }, "\(storedRows)")
        let stored = try await call("mail_attachment_fetch", ["id": "V10:1:5", "part": "2"])
        XCTAssertEqual(stored.objectValue?["status"], "ok")
        let storedAttachment = try XCTUnwrap(stored.objectValue?["attachment"]?.objectValue)
        let storedData = try XCTUnwrap(storedAttachment["content"]?.stringValue).dataDecodedBase64()
        XCTAssertEqual(String(decoding: storedData, as: UTF8.self), "PDF-BYTES-123")
    }

    func testSearchViewsAndSummariesOverFixture() async throws {
        let unread = try await call("mail_messages_search", ["view": "unread"])
        XCTAssertEqual(Set(rowIDs(unread)), [1, 3, 5])

        let inbox = try await call("mail_messages_search", ["view": "inbox"])
        XCTAssertEqual(Set(rowIDs(inbox)), [1, 2, 3, 5, 6])

        let one = try await call("mail_summaries", ["id": "V10:1:3"])
        let summary = try XCTUnwrap(one.objectValue?["summary"]?.objectValue)
        XCTAssertEqual(summary["topLine"], "Follow-up top line")
        XCTAssertEqual(summary["synopsis"], "Follow-up synopsis")

        let listed = try await call("mail_summaries")
        XCTAssertEqual(Set(rowIDs(listed)), [1, 3])
        XCTAssertEqual(listed.objectValue?["count"], .int(2))
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

/// `mail_mailboxes_list` end to end over a synthetic store: stored counts
/// (including a deleted count and a label-only mailbox no message is homed
/// in), the account filter in every engine form, dataclass versus
/// heuristic roleSource, and the nested tree with synthetic parents.
final class MailMailboxesListFixtureTests: XCTestCase {
    private var fixture: MailFixtureStore!

    static let accountA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    static let accountB = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"

    override func setUpWithError() throws {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso)!
        }
        fixture = try MailFixtureStore.makeStore(
            accounts: [
                MailFixtureAccount(id: Self.accountA, email: "alice@example.com"),
                MailFixtureAccount(id: Self.accountB, email: "bob@example.com"),
            ],
            mailboxes: [
                // Stored counts deliberately differ from what the message
                // rows below compute: INBOX holds 3 rows (1 deleted) but
                // Mail's stored deleted_count says 4.
                MailFixtureMailbox(
                    rowID: 1,
                    name: "INBOX",
                    accountID: Self.accountA,
                    totalCount: 5,
                    unreadCount: 2,
                    deletedCount: 4,
                    unseenCount: 2
                ),
                MailFixtureMailbox(
                    rowID: 2,
                    name: "Archive",
                    accountID: Self.accountA,
                    totalCount: 1,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0
                ),
                MailFixtureMailbox(
                    rowID: 3,
                    name: "Brouillons",
                    accountID: Self.accountA,
                    totalCount: 2,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0
                ),
                MailFixtureMailbox(
                    rowID: 4,
                    name: "Drafts",
                    accountID: Self.accountA,
                    totalCount: 1,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0
                ),
                MailFixtureMailbox(rowID: 5, name: "Receipts", accountID: Self.accountA),
                MailFixtureMailbox(
                    rowID: 6,
                    name: "Receipts/2026",
                    accountID: Self.accountA,
                    totalCount: 3,
                    unreadCount: 1,
                    deletedCount: 0,
                    unseenCount: 1
                ),
                MailFixtureMailbox(
                    rowID: 7,
                    name: "Receipts/2026/Tax",
                    accountID: Self.accountA,
                    totalCount: 1,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0
                ),
                MailFixtureMailbox(
                    rowID: 8,
                    name: "Projects/2026",
                    accountID: Self.accountA,
                    totalCount: 2,
                    unreadCount: 2,
                    deletedCount: 0,
                    unseenCount: 2
                ),
                MailFixtureMailbox(
                    rowID: 9,
                    name: "[Gmail]",
                    accountID: Self.accountA,
                    totalCount: 0,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0
                ),
                // No message is homed in All Mail; one is only labelled
                // into it. Its stored counts still report Mail's numbers.
                MailFixtureMailbox(
                    rowID: 10,
                    name: "[Gmail]/All Mail",
                    accountID: Self.accountA,
                    totalCount: 7,
                    unreadCount: 3,
                    deletedCount: 0,
                    unseenCount: 3
                ),
                MailFixtureMailbox(
                    rowID: 11,
                    name: "INBOX",
                    accountID: Self.accountB,
                    totalCount: 4,
                    unreadCount: 1,
                    deletedCount: 0,
                    unseenCount: 1
                ),
            ],
            messages: [
                MailFixtureMessage(
                    rowID: 1,
                    mailboxRowID: 1,
                    subject: "Inbox unread",
                    sender: "alice@example.com",
                    date: date("2026-01-15T09:00:00Z")
                ),
                MailFixtureMessage(
                    rowID: 2,
                    mailboxRowID: 1,
                    subject: "Deleted inbox",
                    sender: "alice@example.com",
                    date: date("2026-01-15T10:00:00Z"),
                    isRead: true,
                    deleted: true
                ),
                MailFixtureMessage(
                    rowID: 3,
                    mailboxRowID: 1,
                    subject: "Labelled everywhere",
                    sender: "alice@example.com",
                    date: date("2026-01-16T09:00:00Z"),
                    labels: [10]
                ),
                MailFixtureMessage(
                    rowID: 4,
                    mailboxRowID: 11,
                    subject: "Bob inbox",
                    sender: "bob@example.com",
                    date: date("2026-01-16T10:00:00Z")
                ),
            ]
        )
    }

    override func tearDown() {
        fixture = nil
    }

    private var accountRecords: [MailFixtureAccountRecord] {
        [
            MailFixtureAccountRecord(
                id: Self.accountA,
                name: "Widget IMAP",
                username: "alice@example.com",
                dataclassMail: [
                    "DraftsMailboxName": "Brouillons",
                    "SentMessagesMailboxName": "Sent Messages",
                    "JunkMailboxName": "Junk",
                    "TrashMailboxName": "Deleted Messages",
                    "ArchiveMailboxName": "Archive",
                    "OutboxMailboxName": "Outbox",
                    "ShouldUseGmailLabelStores": NSNumber(value: true),
                    "HasServerDefinedAllMailMailbox": NSNumber(value: true),
                ],
                identityEmail: "alice@example.com",
                aliases: ["alice-alt@example.com"]
            ),
            MailFixtureAccountRecord(
                id: Self.accountB,
                name: "On My Mac",
                type: "com.apple.account.OnMyDevice",
                dataclassMail: ["OutboxMailboxName": "Outbox"]
            ),
        ]
    }

    private func grantedService() throws -> MailService {
        try fixture.grantedService(
            accountsFolder: fixture.root.appendingPathComponent("Accounts"),
            records: accountRecords
        )
    }

    func testFlatListStoredCountsRowOrderAndHeuristicRoles() async throws {
        let service = fixture.service()
        let result = try await call("mail_mailboxes_list", service: service)
        XCTAssertEqual(result.objectValue?["count"], .int(11))
        let boxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(boxes.compactMap { $0.objectValue?["id"]?.intValue }, (1 ... 11).map { $0 })
        XCTAssertEqual(boxes.compactMap { $0.objectValue?["@id"]?.stringValue }, (1 ... 11).map { "V10:\($0)" })

        let byRow = Dictionary(
            boxes.compactMap { box in box.objectValue?["id"]?.intValue.map { ($0, box.objectValue ?? [:]) } },
            uniquingKeysWith: { first, _ in first }
        )
        // Stored counts pass through verbatim: the deleted count is Mail's
        // stored 4, not the one deleted message row; the label-only All
        // Mail mailbox reports its stored counts with no homed messages.
        let inboxCounts = try XCTUnwrap(byRow[1]?["counts"]?.objectValue)
        XCTAssertEqual(inboxCounts["total"], .int(5))
        XCTAssertEqual(inboxCounts["unread"], .int(2))
        XCTAssertEqual(inboxCounts["deleted"], .int(4))
        XCTAssertEqual(inboxCounts["unseen"], .int(2))
        let allMailCounts = try XCTUnwrap(byRow[10]?["counts"]?.objectValue)
        XCTAssertEqual(allMailCounts["total"], .int(7))
        XCTAssertEqual(allMailCounts["unread"], .int(3))
        XCTAssertEqual(allMailCounts["deleted"], .int(0))
        XCTAssertEqual(allMailCounts["unseen"], .int(3))
        // No stored counts recorded: the counts object is present, all null.
        let receiptsCounts = try XCTUnwrap(byRow[5]?["counts"]?.objectValue)
        XCTAssertEqual(receiptsCounts["total"], .null)
        XCTAssertEqual(receiptsCounts["unread"], .null)
        XCTAssertEqual(receiptsCounts["deleted"], .null)
        XCTAssertEqual(receiptsCounts["unseen"], .null)

        // Without the grant every role is the name heuristic.
        XCTAssertEqual(byRow[3]?["role"], .null)
        XCTAssertEqual(byRow[3]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(byRow[4]?["role"], .string("drafts"))
        XCTAssertEqual(byRow[4]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(byRow[10]?["role"], .string("all-mail"))
        XCTAssertEqual(byRow[10]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(byRow[10]?["path"], .string("[Gmail]/All Mail"))
        XCTAssertEqual(byRow[1]?["accountID"], .string(Self.accountA))
        XCTAssertEqual(byRow[1]?["account"]?.objectValue?["email"], "alice@example.com")
        XCTAssertTrue(
            result.objectValue?["unavailable"]?.objectValue?["accountsDatabase"]?.stringValue?
                .contains("Grant Accounts Access") ?? false,
            "\(result)"
        )
        XCTAssertNil(result.objectValue?["warnings"])
    }

    func testAccountFilterFormsWithoutGrant() async throws {
        let service = fixture.service()
        for token in [Self.accountA, "alice@example.com", "alice@"] {
            let result = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
            let ids = (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
                $0.objectValue?["id"]?.intValue
            }
            XCTAssertEqual(ids, Array(1 ... 10), "token \(token)")
        }
        for token in ["Widget IMAP", "no-such-account"] {
            do {
                _ = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
                XCTFail("Token \(token) must fail without the Accounts grant.")
            } catch {
                XCTAssertTrue(String(describing: error).contains("unknown account"), "\(token): \(error)")
            }
        }
    }

    func testAccountFilterAndRoleSourceWithGrant() async throws {
        let service = try grantedService()
        for token in ["Widget IMAP", "Widget", "alice-alt@example.com", "alice@example.com", Self.accountA] {
            let result = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
            let ids = (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
                $0.objectValue?["id"]?.intValue
            }
            XCTAssertEqual(ids, Array(1 ... 10), "token \(token)")
            XCTAssertNil(result.objectValue?["unavailable"], "token \(token)")
        }
        let bobOnly = try await call("mail_mailboxes_list", ["account": "On My Mac"], service: service)
        XCTAssertEqual(
            (bobOnly.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
                $0.objectValue?["id"]?.intValue
            },
            [11]
        )

        let result = try await call("mail_mailboxes_list", service: service)
        let boxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        let byRow = Dictionary(
            boxes.compactMap { box in box.objectValue?["id"]?.intValue.map { ($0, box.objectValue ?? [:]) } },
            uniquingKeysWith: { first, _ in first }
        )
        // The dataclass names Brouillons as this account's drafts: a role
        // no name heuristic guesses, sourced to the account record.
        XCTAssertEqual(byRow[3]?["role"], .string("drafts"))
        XCTAssertEqual(byRow[3]?["roleSource"], .string("accounts"))
        XCTAssertEqual(byRow[2]?["role"], .string("archive"))
        XCTAssertEqual(byRow[2]?["roleSource"], .string("accounts"))
        // The generically named Drafts mailbox is not the mapped one, so
        // it stays a heuristic guess in the same account, as does INBOX
        // (the dataclass names no inbox).
        XCTAssertEqual(byRow[4]?["role"], .string("drafts"))
        XCTAssertEqual(byRow[4]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(byRow[1]?["role"], .string("inbox"))
        XCTAssertEqual(byRow[1]?["roleSource"], .string("heuristic"))
        XCTAssertNil(result.objectValue?["unavailable"])
    }

    func testTreeNestingSyntheticParentsInfoNamesAndOrdering() async throws {
        try fixture.writeInfoPlist(
            accountID: Self.accountA,
            mailboxName: "Receipts/2026",
            mailboxID: 6,
            displayName: "Taxes 2026"
        )
        try fixture.writeInfoPlist(
            accountID: Self.accountA,
            mailboxName: "[Gmail]/All Mail",
            mailboxID: 10,
            displayName: "All Mail"
        )
        let service = try grantedService()

        let result = try await call("mail_mailboxes_list", ["tree": true], service: service)
        XCTAssertEqual(result.objectValue?["count"], .int(11))
        let roots = try XCTUnwrap(result.objectValue?["tree"]?.arrayValue)
        let rootA = try XCTUnwrap(roots.first { $0.objectValue?["account"] == .string(Self.accountA) }?.objectValue)
        XCTAssertEqual(rootA["path"], .string(""))
        let children = try XCTUnwrap(rootA["children"]?.arrayValue)
        XCTAssertEqual(
            children.compactMap { $0.objectValue?["path"]?.stringValue },
            ["Archive", "Brouillons", "Drafts", "INBOX", "Projects", "Receipts", "[Gmail]"]
        )

        func child(_ path: String, under parent: [String: Value]) throws -> [String: Value] {
            let kids = try XCTUnwrap(parent["children"]?.arrayValue)
            return try XCTUnwrap(kids.first { $0.objectValue?["path"] == .string(path) }?.objectValue)
        }

        let receipts = try child("Receipts", under: rootA)
        XCTAssertNotEqual(receipts["mailbox"], .null)
        let taxes = try child("Receipts/2026", under: receipts)
        // The Info.plist MailboxName names the tree node and its mailbox.
        XCTAssertEqual(taxes["name"], .string("Taxes 2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["name"], .string("Taxes 2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["path"], .string("Receipts/2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["info"]?.objectValue?["MailboxName"], .string("Taxes 2026"))
        let tax = try child("Receipts/2026/Tax", under: taxes)
        XCTAssertEqual(tax["name"], .string("Tax"))
        XCTAssertNotEqual(tax["mailbox"], .null)

        // Projects has no mailbox row: a synthetic parent node.
        let projects = try child("Projects", under: rootA)
        XCTAssertEqual(projects["mailbox"], .null)
        XCTAssertEqual(projects["name"], .string("Projects"))
        let projects2026 = try child("Projects/2026", under: projects)
        XCTAssertNotEqual(projects2026["mailbox"], .null)

        let gmail = try child("[Gmail]", under: rootA)
        let allMail = try child("[Gmail]/All Mail", under: gmail)
        XCTAssertEqual(allMail["mailbox"]?.objectValue?["role"], .string("all-mail"))
        XCTAssertEqual(allMail["mailbox"]?.objectValue?["roleSource"], .string("accounts"))
        // Found through the percent-decoded folder name, as the engine's
        // locator unquotes the URL segments.
        XCTAssertEqual(allMail["mailbox"]?.objectValue?["info"]?.objectValue?["MailboxName"], .string("All Mail"))
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:], service: MailService) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }
}

/// `mail_mailboxes_list` over file-URL (On My Mac) mailboxes: the account,
/// path and name derived from the store folder, the account filter in its
/// folder-UUID, partial, name and ambiguous forms with and without the
/// Accounts grant, dataclass versus heuristic roles for file mailboxes in
/// one fixture, and the tree over derived paths with an Info.plist name.
final class MailMailboxesFileURLFixtureTests: XCTestCase {
    private var fixture: MailFixtureStore!

    static let accountA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    static let localAccount = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"

    override func setUpWithError() throws {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso)!
        }
        fixture = try MailFixtureStore.makeStore(
            // The local account is absent from the account map, as an
            // On My Mac account with no address is.
            accounts: [
                MailFixtureAccount(id: Self.accountA, email: "alice@example.com")
            ],
            mailboxes: [
                MailFixtureMailbox(
                    rowID: 1,
                    name: "Drafts",
                    accountID: Self.localAccount,
                    totalCount: 2,
                    unreadCount: 1,
                    deletedCount: 0,
                    unseenCount: 1,
                    fileBacked: true
                ),
                MailFixtureMailbox(
                    rowID: 2,
                    name: "Receipts",
                    accountID: Self.localAccount,
                    totalCount: 3,
                    unreadCount: 1,
                    deletedCount: 2,
                    unseenCount: 1,
                    fileBacked: true
                ),
                MailFixtureMailbox(
                    rowID: 3,
                    name: "Receipts/2026",
                    accountID: Self.localAccount,
                    totalCount: 1,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0,
                    fileBacked: true
                ),
                MailFixtureMailbox(
                    rowID: 4,
                    name: "Brouillons",
                    accountID: Self.localAccount,
                    totalCount: 2,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0,
                    fileBacked: true
                ),
                MailFixtureMailbox(
                    rowID: 5,
                    name: "Sent Messages",
                    accountID: Self.localAccount,
                    totalCount: 4,
                    unreadCount: 0,
                    deletedCount: 0,
                    unseenCount: 0,
                    fileBacked: true
                ),
                MailFixtureMailbox(
                    rowID: 6,
                    name: "INBOX",
                    accountID: Self.accountA,
                    totalCount: 5,
                    unreadCount: 2,
                    deletedCount: 4,
                    unseenCount: 2
                ),
            ],
            messages: [
                MailFixtureMessage(
                    rowID: 1,
                    mailboxRowID: 1,
                    subject: "Local draft",
                    sender: "alice@example.com",
                    date: date("2026-01-15T09:00:00Z")
                ),
                MailFixtureMessage(
                    rowID: 2,
                    mailboxRowID: 1,
                    subject: "Deleted local draft",
                    sender: "alice@example.com",
                    date: date("2026-01-15T10:00:00Z"),
                    isRead: true,
                    deleted: true
                ),
                MailFixtureMessage(
                    rowID: 3,
                    mailboxRowID: 6,
                    subject: "Inbox unread",
                    sender: "alice@example.com",
                    date: date("2026-01-16T09:00:00Z")
                ),
            ]
        )
    }

    override func tearDown() {
        fixture = nil
    }

    private var accountRecords: [MailFixtureAccountRecord] {
        [
            MailFixtureAccountRecord(
                id: Self.accountA,
                name: "Widget IMAP",
                username: "alice@example.com",
                dataclassMail: ["DraftsMailboxName": "Drafts"],
                identityEmail: "alice@example.com"
            ),
            MailFixtureAccountRecord(
                id: Self.localAccount,
                name: "On My Mac",
                type: "com.apple.account.OnMyDevice",
                dataclassMail: [
                    "DraftsMailboxName": "Brouillons",
                    "SentMessagesMailboxName": "Sent Messages",
                    "OutboxMailboxName": "Outbox",
                ]
            ),
        ]
    }

    private func grantedService() throws -> MailService {
        try fixture.grantedService(
            accountsFolder: fixture.root.appendingPathComponent("Accounts"),
            records: accountRecords
        )
    }

    private func byRow(_ result: Value) throws -> [Int: [String: Value]] {
        let boxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        return Dictionary(
            boxes.compactMap { box in box.objectValue?["id"]?.intValue.map { ($0, box.objectValue ?? [:]) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func ids(_ result: Value) -> [Int] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["id"]?.intValue
        }
    }

    func testFileMailboxesFlatDerivationWithoutGrant() async throws {
        let result = try await call("mail_mailboxes_list", service: fixture.service())
        XCTAssertEqual(ids(result), [1, 2, 3, 4, 5, 6])
        let rows = try byRow(result)

        let drafts = try XCTUnwrap(rows[1])
        XCTAssertTrue(drafts["url"]?.stringValue?.hasPrefix("file://") ?? false, "\(drafts)")
        XCTAssertTrue(drafts["url"]?.stringValue?.contains("Drafts.mbox") ?? false, "\(drafts)")
        XCTAssertEqual(drafts["path"], .string("Drafts"))
        XCTAssertEqual(drafts["name"], .string("Drafts"))
        XCTAssertEqual(drafts["accountID"], .string(Self.localAccount))
        XCTAssertEqual(drafts["account"]?.objectValue?["@id"], .string(Self.localAccount))
        XCTAssertEqual(drafts["role"], .string("drafts"))
        XCTAssertEqual(drafts["roleSource"], .string("heuristic"))
        XCTAssertEqual(drafts["counts"]?.objectValue?["total"], .int(2))
        XCTAssertEqual(drafts["counts"]?.objectValue?["unread"], .int(1))
        XCTAssertEqual(drafts["counts"]?.objectValue?["deleted"], .int(0))
        XCTAssertEqual(drafts["counts"]?.objectValue?["unseen"], .int(1))

        XCTAssertEqual(rows[2]?["path"], .string("Receipts"))
        XCTAssertEqual(rows[2]?["counts"]?.objectValue?["deleted"], .int(2))
        XCTAssertEqual(rows[3]?["path"], .string("Receipts/2026"))
        XCTAssertEqual(rows[3]?["name"], .string("2026"))
        XCTAssertEqual(rows[4]?["path"], .string("Brouillons"))
        XCTAssertEqual(rows[4]?["role"], .null)
        XCTAssertEqual(rows[4]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(rows[5]?["path"], .string("Sent Messages"))
        XCTAssertEqual(rows[5]?["name"], .string("Sent Messages"))
        XCTAssertEqual(rows[5]?["role"], .string("sent"))
        XCTAssertEqual(rows[5]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(rows[6]?["path"], .string("INBOX"))
        XCTAssertEqual(rows[6]?["accountID"], .string(Self.accountA))
        XCTAssertTrue(
            result.objectValue?["unavailable"]?.objectValue?["accountsDatabase"]?.stringValue?
                .contains("Grant Accounts Access") ?? false,
            "\(result)"
        )
    }

    func testFileAccountFilterFormsWithoutGrant() async throws {
        let service = fixture.service()
        for token in [Self.localAccount, "CCCC"] {
            let result = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
            XCTAssertEqual(ids(result), [1, 2, 3, 4, 5], "token \(token)")
        }
        for token in ["On My Mac", "no-such-account"] {
            do {
                _ = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
                XCTFail("Token \(token) must fail without the Accounts grant.")
            } catch {
                XCTAssertTrue(String(describing: error).contains("unknown account"), "\(token): \(error)")
            }
        }
        // Both account UUIDs contain "8": without the grant the ambiguous
        // partial refuses rather than guessing.
        do {
            _ = try await call("mail_mailboxes_list", ["account": "8"], service: service)
            XCTFail("An ambiguous partial must fail without the Accounts grant.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("ambiguous"), "\(error)")
        }
    }

    func testFileAccountFilterAndDataclassRolesWithGrant() async throws {
        let service = try grantedService()
        for token in ["On My Mac", "On My", Self.localAccount] {
            let result = try await call("mail_mailboxes_list", ["account": .string(token)], service: service)
            XCTAssertEqual(ids(result), [1, 2, 3, 4, 5], "token \(token)")
            XCTAssertNil(result.objectValue?["unavailable"], "token \(token)")
        }
        // The engine's match_account breaks a partial tie toward a real
        // mail-store account, first such account: the IMAP record here.
        let tied = try await call("mail_mailboxes_list", ["account": "8"], service: service)
        XCTAssertEqual(ids(tied), [6])

        let rows = try byRow(try await call("mail_mailboxes_list", service: service))
        // The local account's dataclass names Brouillons its drafts and
        // Sent Messages its sent box: roles no .mbox name alone sources
        // to the account record.
        XCTAssertEqual(rows[4]?["role"], .string("drafts"))
        XCTAssertEqual(rows[4]?["roleSource"], .string("accounts"))
        XCTAssertEqual(rows[5]?["role"], .string("sent"))
        XCTAssertEqual(rows[5]?["roleSource"], .string("accounts"))
        // The generically named Drafts folder is not the mapped one, so
        // it stays a heuristic guess in the same fixture.
        XCTAssertEqual(rows[1]?["role"], .string("drafts"))
        XCTAssertEqual(rows[1]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(rows[6]?["role"], .string("inbox"))
        XCTAssertEqual(rows[6]?["roleSource"], .string("heuristic"))
    }

    func testFileTreeDerivationAndInfoName() async throws {
        try fixture.writeInfoPlist(
            accountID: Self.localAccount,
            mailboxName: "Receipts/2026",
            mailboxID: 3,
            displayName: "Taxes 2026"
        )
        let result = try await call("mail_mailboxes_list", ["tree": true], service: try grantedService())
        XCTAssertEqual(result.objectValue?["count"], .int(6))
        let roots = try XCTUnwrap(result.objectValue?["tree"]?.arrayValue)
        XCTAssertEqual(
            roots.compactMap { $0.objectValue?["account"]?.stringValue },
            [Self.accountA, Self.localAccount]
        )

        let local = try XCTUnwrap(roots.first { $0.objectValue?["account"] == .string(Self.localAccount) }?.objectValue)
        let children = try XCTUnwrap(local["children"]?.arrayValue)
        XCTAssertEqual(
            children.compactMap { $0.objectValue?["path"]?.stringValue },
            ["Brouillons", "Drafts", "Receipts", "Sent Messages"]
        )

        func child(_ path: String, under parent: [String: Value]) throws -> [String: Value] {
            let kids = try XCTUnwrap(parent["children"]?.arrayValue)
            return try XCTUnwrap(kids.first { $0.objectValue?["path"] == .string(path) }?.objectValue)
        }

        let receipts = try child("Receipts", under: local)
        XCTAssertEqual(receipts["name"], .string("Receipts"))
        let taxes = try child("Receipts/2026", under: receipts)
        XCTAssertEqual(taxes["name"], .string("Taxes 2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["name"], .string("Taxes 2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["path"], .string("Receipts/2026"))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["accountID"], .string(Self.localAccount))
        XCTAssertEqual(taxes["mailbox"]?.objectValue?["info"]?.objectValue?["MailboxName"], .string("Taxes 2026"))
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:], service: MailService) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }
}

private extension String {
    func dataDecodedBase64() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: self))
    }
}
