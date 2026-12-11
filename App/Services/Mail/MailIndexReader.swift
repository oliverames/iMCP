import Darwin
import Envelope
import Foundation
import JSONSchema
import SQLite3
import os

// MARK: - Tier B direct index reader

/// Why the direct Envelope Index reader could not answer.
///
/// The reader opens the same index file Envelope resolves, read-only, under
/// the same scoped Mail folder grant. It refuses rather than inventing
/// values: a store whose schema lacks a column a tool needs is named plainly,
/// as the engine's optional-column handling names it.
enum MailIndexError: LocalizedError, Equatable {
    case indexNotReadable(String)
    case unsupportedSchema(String)
    case queryFailed(String)
    case databaseBusy

    var errorDescription: String? {
        switch self {
        case .indexNotReadable(let reason):
            return "The Envelope Index could not be opened read-only directly: \(reason)"
        case .unsupportedSchema(let reason):
            return "This store's Envelope Index does not support that read: \(reason)"
        case .queryFailed(let reason):
            return "The Envelope Index query failed: \(reason)"
        case .databaseBusy:
            return "Mail reading is busy. Try again later."
        }
    }
}

/// A value bound to a `?` placeholder in a direct-index query.
enum MailIndexBinding: Sendable, Equatable {
    case text(String)
    case integer(Int64)
    case double(Double)
}

private extension Double {
    /// `Int64(self)` traps for non-finite values and magnitudes past
    /// Int64.max, which a corrupt REAL column can hold; those read as nil.
    var int64ValueIfFinite: Int64? {
        guard isFinite, self < 9.223_372_036_854_776e18, self >= -9.223_372_036_854_776e18 else {
            return nil
        }
        return Int64(self)
    }

    var intValueIfFinite: Int? {
        guard let value = int64ValueIfFinite else { return nil }
        return Int(exactly: value)
    }
}

/// One column value read from the index, typed the way SQLite stored it.
struct MailIndexValue: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case null
        case integer(Int64)
        case double(Double)
        case text(String)
        case blob(Data)
    }

    let kind: Kind

    var int64Value: Int64? {
        switch kind {
        case .integer(let value): value
        case .double(let value): value.int64ValueIfFinite
        default: nil
        }
    }

    var doubleValue: Double? {
        switch kind {
        case .double(let value): value
        case .integer(let value): Double(value)
        default: nil
        }
    }

    var textValue: String? {
        if case .text(let value) = kind { value } else { nil }
    }

    var blobValue: Data? {
        if case .blob(let value) = kind { value } else { nil }
    }

    /// This column as a tool value, typed the way SQLite stored it:
    /// blobs become their base64 text, as `MailPlists.value(from:)` does.
    var toolValue: Value {
        switch kind {
        case .null: .null
        case .integer(let value): .int(Int(clamping: value))
        case .double(let value): .double(value)
        case .text(let value): .string(value)
        case .blob(let value): .string(value.base64EncodedString())
        }
    }
}

/// The tables and columns this store's Envelope Index actually has.
///
/// Detection mirrors the engine's schema.py: optional columns disable the
/// fields that need them instead of failing every read.
struct MailIndexSchema: Sendable, Equatable {
    let tables: [String: [String]]

    func hasTable(_ name: String) -> Bool {
        tables[name] != nil
    }

    func hasColumn(_ table: String, _ column: String) -> Bool {
        tables[table]?.contains(column) ?? false
    }

    /// Whether generated summaries can be read: the blob table or the reference column.
    var hasGeneratedSummaries: Bool {
        hasTable("generated_summaries") || hasColumn("message_global_data", "generated_summary")
    }
}

/// The schema census one index read produced: its properties rows, a row
/// count per table, and the tables that could not be counted.
struct MailIndexCensus: Sendable, Equatable {
    let properties: [String: MailIndexValue]
    let counts: [String: Int]
    let censusFailures: [String]
}

/// Which Tier B reads this store's schema supports, for `mail_status`.
struct MailIndexFeatures: Sendable, Equatable {
    let flagged: Bool
    let flagColor: Bool
    let isUrgent: Bool
    let conversationID: Bool
    let deleted: Bool
    let unsubscribeType: Bool
    let dateSent: Bool
    let displayDate: Bool
    let modelCategory: Bool
    let modelSubcategory: Bool
    let categoryIsTemporary: Bool
    let categoryModelVersion: Bool
    let modelHighImpact: Bool
    let generatedSummaries: Bool
    let followUp: Bool
    let readLater: Bool
    let sendLaterDate: Bool
    let attachmentsTable: Bool
    let labelsTable: Bool
    let summariesTable: Bool
    let messageIDHeader: Bool
    let globalMessageID: Bool
    let propertiesTable: Bool
    let eventsTable: Bool
    let richLinksTables: Bool
    let serverMessagesTable: Bool
    let recipientsTable: Bool
    let businessesTable: Bool
    let sendersTable: Bool

    static func make(schema: MailIndexSchema) -> MailIndexFeatures {
        let globalData = schema.hasTable("message_global_data")
        func globalColumn(_ column: String) -> Bool {
            globalData && schema.hasColumn("message_global_data", column)
        }
        return MailIndexFeatures(
            flagged: schema.hasColumn("messages", "flagged"),
            flagColor: schema.hasColumn("messages", "flag_color"),
            isUrgent: schema.hasColumn("messages", "is_urgent"),
            conversationID: schema.hasColumn("messages", "conversation_id"),
            deleted: schema.hasColumn("messages", "deleted"),
            unsubscribeType: schema.hasColumn("messages", "unsubscribe_type"),
            dateSent: schema.hasColumn("messages", "date_sent"),
            displayDate: schema.hasColumn("messages", "display_date"),
            modelCategory: globalColumn("model_category"),
            modelSubcategory: globalColumn("model_subcategory"),
            categoryIsTemporary: globalColumn("category_is_temporary"),
            categoryModelVersion: globalColumn("category_model_version"),
            modelHighImpact: globalColumn("model_high_impact"),
            generatedSummaries: schema.hasGeneratedSummaries,
            followUp: globalColumn("follow_up_start_date") || globalColumn("follow_up_end_date"),
            readLater: globalColumn("read_later_date"),
            sendLaterDate: globalColumn("send_later_date"),
            attachmentsTable: schema.hasTable("attachments"),
            labelsTable: schema.hasTable("labels"),
            summariesTable: schema.hasTable("summaries"),
            messageIDHeader: globalColumn("message_id_header"),
            globalMessageID: schema.hasColumn("messages", "global_message_id"),
            propertiesTable: schema.hasTable("properties"),
            eventsTable: schema.hasTable("events"),
            richLinksTables: schema.hasTable("rich_links") && schema.hasTable("message_rich_links"),
            serverMessagesTable: schema.hasTable("server_messages"),
            recipientsTable: schema.hasTable("recipients"),
            businessesTable: schema.hasTable("businesses"),
            sendersTable: schema.hasTable("senders")
        )
    }
}

/// The `mail_index_schema` census object, shaped like the engine's
/// `schema` command output (`SchemaInfo.to_json` in engine/schema.py,
/// Federico Viticci, MIT licensed): the store's labels and properties,
/// every table's columns and census count, which optional columns this
/// store records, which feature reads the schema supports, and the
/// warnings the engine raises for missing tables or an unknown version.
/// The engine's own contract fields stay behind; iMCP+ shapes its own.
enum MailSchemaCensus {
    /// Tables the engine's schema detection requires (`REQUIRED_TABLES`).
    static let requiredTables = ["messages", "mailboxes", "subjects", "addresses", "properties"]

    /// The index version the engine knows (`KNOWN_VERSION`).
    static let knownVersion = 4

    /// Optional columns probed one by one (`OPTIONAL_COLUMNS`), in the
    /// engine's order.
    static let optionalColumns: [(table: String, columns: [String])] = [
        (
            "messages",
            [
                "is_urgent", "display_date", "document_id", "unsubscribe_type", "flag_color",
                "brand_indicator", "list_id_hash", "searchable_message", "fuzzy_ancestor",
                "automated_conversation", "root_status", "type", "color", "date_last_viewed",
                "global_message_id", "remote_id", "date_sent", "size", "conversation_id",
                "read", "flagged", "deleted", "flags", "summary", "sender", "subject",
                "subject_prefix", "mailbox", "remote_mailbox", "message_id",
            ]
        ),
        (
            "message_global_data",
            [
                "model_category", "model_subcategory", "category_is_temporary",
                "category_model_version", "model_high_impact", "model_analytics",
                "generated_summary", "urgent", "message_id_header", "follow_up_start_date",
                "follow_up_end_date", "read_later_date", "send_later_date", "due_by",
                "message_id", "validation_state",
            ]
        ),
        ("attachments", ["attachment_id", "name", "message"]),
        (
            "mailboxes",
            [
                "url", "total_count", "unread_count", "deleted_count", "unseen_count",
                "unread_count_adjusted_for_duplicates", "source",
            ]
        ),
        ("labels", ["message_id", "mailbox_id"]),
        ("recipients", ["message", "address", "type", "position"]),
        (
            "events",
            [
                "message_id", "start_date", "end_date", "location", "is_all_day", "ical_uid",
                "is_response_requested", "out_of_date", "processed", "associated_id_string",
                "original_receiving_account",
            ]
        ),
        ("rich_links", ["title", "url", "hash"]),
        ("message_rich_links", ["global_message_id", "rich_link"]),
        ("searchable_messages", ["message_body_indexed", "reindex_type", "message", "transaction_id"]),
        ("server_messages", ["junk_level", "junk_level_set_by_user", "message", "draft", "forwarded", "redirected"]),
        ("summaries", ["summary"]),
        ("generated_summaries", ["summary", "status"]),
        ("senders", ["bucket", "user_initiated", "contact_identifier"]),
    ]

    /// Whether the Biome mail-intelligence stream directory exists under
    /// the Mail root. Present means present and not decoded, as the
    /// engine reports it (`biome_schema_status`, engine/plists.py).
    static func biomeStatus(mailRoot: URL) -> String {
        for candidate in [
            mailRoot.appendingPathComponent("BiomeStream/mailIntelligence"),
            mailRoot.appendingPathComponent("MailData/BiomeStream/mailIntelligence"),
        ] {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            {
                return "present, not_decoded"
            }
        }
        return "absent"
    }

    static func value(
        schema: MailIndexSchema,
        storeName: String,
        properties: [String: Value],
        counts: [String: Int],
        failedTables: [String],
        biome: String
    ) -> Value {
        func intProperty(_ key: String) -> Int? {
            switch properties[key] {
            case .int(let value): value
            case .double(let value): value.intValueIfFinite
            case .string(let value): Int(value)
            default: nil
            }
        }
        func stringProperty(_ key: String) -> String? {
            if case .string(let value) = properties[key], !value.isEmpty {
                return value
            }
            return nil
        }
        let major = intProperty("version")
        let schemaLabel: String
        if let major {
            schemaLabel = intProperty("minor_version").map { "\(major).\($0)" } ?? "\(major)"
        } else {
            schemaLabel = "unknown"
        }

        var warnings: [String] = []
        for table in requiredTables where !schema.hasTable(table) {
            warnings.append("missing_table:\(table)")
        }
        if let major {
            if major != knownVersion {
                warnings.append("schema_version_unknown:\(major)")
            }
        } else {
            warnings.append("schema_version_unknown")
        }
        for table in failedTables {
            warnings.append("census_failed:\(table)")
        }

        func tablePresence(_ table: String) -> Value {
            guard schema.hasTable(table) else { return .bool(false) }
            return counts[table] == 0 ? .string("table_present_empty") : .bool(true)
        }
        func globalColumn(_ column: String) -> Bool {
            schema.hasColumn("message_global_data", column)
        }

        var tables: [String: Value] = [:]
        for name in schema.tables.keys.sorted() {
            var entry: [String: Value] = [
                "columns": .array((schema.tables[name] ?? []).map(Value.string))
            ]
            if let count = counts[name] {
                entry["count"] = .int(count)
            }
            tables[name] = .object(entry)
        }

        var optional: [String: Value] = [:]
        for (table, columns) in optionalColumns {
            for column in columns {
                optional["\(table).\(column)"] = .bool(schema.hasColumn(table, column))
            }
        }

        return .object([
            "status": .string("ok"),
            "store": .object([
                "version": .string(storeName),
                "schema": .string(schemaLabel),
                "uuid": stringProperty("UUID").map(Value.string) ?? .null,
                "categorizationVersion": intProperty("CategorizationVersion").map(Value.int) ?? .null,
                "feature2026Version": intProperty("feature2026_version").map(Value.int) ?? .null,
                "lastWriteFrameworkVersion": stringProperty("last_write_framework_version").map(Value.string) ?? .null,
                "writeGeneration": intProperty("WriteTransactionGeneration").map(Value.int) ?? .null,
            ]),
            "properties": .object(properties),
            "tables": .object(tables),
            "optionalColumns": .object(optional),
            "features": .object([
                "categories": .bool(globalColumn("model_category")),
                "subcategory": .bool(globalColumn("model_subcategory")),
                "highImpact": .bool(globalColumn("model_high_impact")),
                "temporary": .bool(globalColumn("category_is_temporary")),
                "generatedSummaries": .bool(
                    schema.hasTable("generated_summaries") || globalColumn("generated_summary")
                ),
                "timeSensitive": .bool(schema.hasColumn("messages", "is_urgent")),
                "followUp": .bool(globalColumn("follow_up_start_date")),
                "remindMe": .bool(globalColumn("read_later_date")),
                "sendLater": .bool(globalColumn("send_later_date")),
                "events": tablePresence("events"),
                "dataDetection": tablePresence("data_detection_results"),
                "richLinks": .bool(schema.hasTable("rich_links")),
                "labels": .bool(schema.hasTable("labels")),
                // There is deliberately no body search index to build:
                // body search runs on demand (bounded scans), as
                // `mail_status` already reports.
                "bodyIndex": .bool(false),
                "biome": .string(biome),
            ]),
            "warnings": .array(warnings.map(Value.string)),
        ])
    }
}

/// How a Tier B list is ordered.
enum MailIndexSort: String, Sendable, Equatable {
    case received
    case sent
    case display
}

/// What a Tier B list keeps.
enum MailIndexListPredicate: Sendable, Equatable {
    case flagged(colorCode: Int64?)
    case urgent
    case followUp
    case summaries
    case readLater
    case highImpact
    /// Send Later rows: a non-zero send_later_date, or any row filed in a
    /// Send Later mailbox (the engine's `send_later_sql_predicate`).
    case sendLater(mailboxRowIDs: [Int64])

    /// Whether list rows for this predicate carry the engine's
    /// primaryReason and followUp decorations (its urgent, follow-up,
    /// high-impact and send-later lists do; flagged does not).
    var decoratesIntelligenceRows: Bool {
        switch self {
        case .urgent, .followUp, .highImpact, .sendLater: true
        case .flagged, .summaries, .readLater: false
        }
    }
}

/// The scope a Tier B list query applies, after token resolution.
struct MailIndexScope: Sendable, Equatable {
    var mailboxRowIDs: [Int64]?
    var unreadOnly: Bool = false
    var since: Date?
    var excludeDeleted: Bool = true
}

/// Store-wide message totals, as the engine's `_stats_message_totals` counts them.
struct MailIndexTotals: Sendable, Equatable {
    let total: Int
    let unread: Int?
    let flagged: Int?
    let deleted: Int?
}

/// One mailbox's computed message buckets.
struct MailboxMessageCounts: Sendable, Equatable {
    let total: Int
    let live: Int
    let deleted: Int?
    let unread: Int?
}

/// Counts Mail maintains on the mailboxes table itself.
struct MailboxStoredCounts: Sendable, Equatable {
    let total: Int?
    let unread: Int?
    let deleted: Int?
    let unseen: Int?

    var value: Value {
        .object([
            "total": total.map { Value.int($0) } ?? .null,
            "unread": unread.map { Value.int($0) } ?? .null,
            "deleted": deleted.map { Value.int($0) } ?? .null,
            "unseen": unseen.map { Value.int($0) } ?? .null,
        ])
    }
}

/// One grouped category count row.
struct MailCategoryCountRow: Sendable, Equatable {
    let modelCategory: Int64?
    let modelSubcategory: Int64?
    let highImpact: Int64
    let temporary: Int64
    let count: Int64
}

/// One inbox category view, as the engine's `mail_inbox --category` names
/// them (engine/categories.py `category_sql_predicate`).
enum MailInboxCategory: String, Sendable, Equatable {
    case all
    case primary
    case transactions
    case updates
    case promotions
    case uncategorized

    /// The model_category code for the plain category views.
    var code: Int64? {
        switch self {
        case .transactions: 1
        case .updates: 2
        case .promotions: 3
        case .all, .primary, .uncategorized: nil
        }
    }
}

/// SQL for the direct index reads, built only from columns this store has.
///
/// The predicates, scope membership (home mailbox or Gmail-style label),
/// deleted handling, sort expressions, and category grouping mirror the
/// engine's categories.py and commands_reads.py queries. Builders throw
/// `MailIndexError.unsupportedSchema` naming the missing column instead of
/// emitting SQL SQLite would reject.
enum MailIndexQuery {
    struct Built: Sendable, Equatable {
        let sql: String
        let bindings: [MailIndexBinding]
    }

    static func unsupported(_ what: String) -> MailIndexError {
        .unsupportedSchema("\(what) is not present in this store's Envelope Index, so this cannot be read from it")
    }

    static func joins(schema: MailIndexSchema) -> String {
        var joins = ["LEFT JOIN mailboxes b ON b.ROWID = m.mailbox"]
        if schema.hasTable("subjects"), schema.hasColumn("messages", "subject") {
            joins.append("LEFT JOIN subjects s ON s.ROWID = m.subject")
        }
        if schema.hasTable("addresses"), schema.hasColumn("messages", "sender") {
            joins.append("LEFT JOIN addresses a ON a.ROWID = m.sender")
        }
        if schema.hasTable("summaries"), schema.hasColumn("messages", "summary") {
            joins.append("LEFT JOIN summaries sm ON sm.ROWID = m.summary")
        }
        if schema.hasTable("message_global_data"), schema.hasColumn("messages", "global_message_id") {
            joins.append("LEFT JOIN message_global_data mgd ON mgd.ROWID = m.global_message_id")
        }
        return joins.joined(separator: "\n")
    }

    static func selectList(schema: MailIndexSchema) -> String {
        var columns = ["m.ROWID AS id", "m.mailbox AS mailbox", "b.url AS mailbox_url"]
        let messageColumns: [(String, String)] = [
            ("global_message_id", "global_message_id"),
            ("conversation_id", "conversation_id"),
            ("message_id", "message_id"),
            ("read", "read"),
            ("flagged", "flagged"),
            ("flags", "flags"),
            ("flag_color", "flag_color"),
            ("is_urgent", "is_urgent"),
            ("deleted", "deleted"),
            ("unsubscribe_type", "unsubscribe_type"),
            ("date_sent", "date_sent"),
            ("date_received", "date_received"),
            ("display_date", "display_date"),
            ("size", "size"),
            ("type", "type"),
            ("remote_id", "remote_id"),
            ("document_id", "document_id"),
            ("subject", "subject_fk"),
            ("subject_prefix", "subject_prefix"),
        ]
        for (column, alias) in messageColumns where schema.hasColumn("messages", column) {
            columns.append("m.\(column) AS \(alias)")
        }
        if schema.hasTable("subjects") {
            columns.append("s.subject AS subject_text")
        }
        if schema.hasTable("addresses"), schema.hasColumn("messages", "sender") {
            columns.append("a.address AS sender_address")
            if schema.hasColumn("addresses", "comment") {
                columns.append("a.comment AS sender_comment")
            }
        }
        if schema.hasTable("summaries"), schema.hasColumn("messages", "summary") {
            columns.append("sm.summary AS preview_text")
        }
        if schema.hasTable("message_global_data"), schema.hasColumn("messages", "global_message_id") {
            let globalColumns = [
                "model_category", "model_subcategory", "category_is_temporary",
                "category_model_version", "model_high_impact", "generated_summary",
                "follow_up_start_date", "follow_up_end_date", "read_later_date",
                "send_later_date", "message_id_header",
            ]
            for column in globalColumns where schema.hasColumn("message_global_data", column) {
                columns.append("mgd.\(column) AS \(column)")
            }
        }
        return columns.joined(separator: ", ")
    }

    static func predicateClause(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate
    ) throws -> (String, [MailIndexBinding]) {
        switch predicate {
        case .flagged(let colorCode):
            guard schema.hasColumn("messages", "flagged") else {
                throw unsupported("messages.flagged")
            }
            if let colorCode {
                guard schema.hasColumn("messages", "flag_color") else {
                    throw unsupported("messages.flag_color")
                }
                return ("m.flagged = 1 AND m.flag_color = ?", [.integer(colorCode)])
            }
            return ("m.flagged = 1", [])
        case .urgent:
            guard schema.hasColumn("messages", "is_urgent") else {
                throw unsupported("messages.is_urgent")
            }
            return ("m.is_urgent = 1", [])
        case .followUp:
            return try globalDateClause(
                schema: schema,
                columns: ["follow_up_start_date", "follow_up_end_date"],
                feature: "follow-up dates"
            )
        case .summaries:
            guard schema.hasColumn("message_global_data", "generated_summary") else {
                throw unsupported("message_global_data.generated_summary")
            }
            return ("mgd.generated_summary IS NOT NULL", [])
        case .readLater:
            return try globalDateClause(
                schema: schema,
                columns: ["read_later_date"],
                feature: "read_later_date rows"
            )
        case .highImpact:
            guard schema.hasTable("message_global_data"),
                schema.hasColumn("message_global_data", "model_high_impact"),
                schema.hasColumn("messages", "global_message_id")
            else {
                throw unsupported("message_global_data.model_high_impact")
            }
            return ("mgd.model_high_impact = 1", [])
        case .sendLater(let mailboxRowIDs):
            var parts: [String] = []
            var bindings: [MailIndexBinding] = []
            if schema.hasTable("message_global_data"),
                schema.hasColumn("messages", "global_message_id"),
                schema.hasColumn("message_global_data", "send_later_date")
            {
                parts.append("(mgd.send_later_date IS NOT NULL AND mgd.send_later_date != 0)")
            }
            if !mailboxRowIDs.isEmpty {
                let marks = mailboxRowIDs.map { _ in "?" }.joined(separator: ", ")
                parts.append("m.mailbox IN (\(marks))")
                bindings += mailboxRowIDs.map(MailIndexBinding.integer)
            }
            guard !parts.isEmpty else {
                throw unsupported(
                    "message_global_data.send_later_date (and no Send Later mailbox names the scheduled rows)"
                )
            }
            return ("(" + parts.joined(separator: " OR ") + ")", bindings)
        }
    }

    /// The send-later predicate (`send_later_sql_predicate` in the engine's
    /// intelligence.py): rows Mail scheduled, by its send_later_date, or
    /// rows filed in a send-later-role mailbox. With no such mailbox this
    /// store names, the mailbox side falls back to the SendLater mailboxes
    /// Mail itself names in their URLs, as the engine does.
    static func sendLaterClause(
        schema: MailIndexSchema,
        sendLaterMailboxIDs: [Int64]
    ) throws -> Built {
        guard schema.hasTable("message_global_data"),
            schema.hasColumn("messages", "global_message_id"),
            schema.hasColumn("message_global_data", "send_later_date")
        else {
            throw unsupported("message_global_data.send_later_date")
        }
        let scheduled = "(mgd.send_later_date IS NOT NULL AND mgd.send_later_date != 0)"
        if sendLaterMailboxIDs.isEmpty {
            return Built(
                sql: "(\(scheduled) OR b.url LIKE '%SendLater%')",
                bindings: []
            )
        }
        let marks = sendLaterMailboxIDs.map { _ in "?" }.joined(separator: ", ")
        return Built(
            sql: "(\(scheduled) OR m.mailbox IN (\(marks)))",
            bindings: sendLaterMailboxIDs.map(MailIndexBinding.integer)
        )
    }

    private static func globalDateClause(
        schema: MailIndexSchema,
        columns: [String],
        feature: String
    ) throws -> (String, [MailIndexBinding]) {
        let present = columns.filter { schema.hasColumn("message_global_data", $0) }
        guard schema.hasTable("message_global_data"),
            schema.hasColumn("messages", "global_message_id"), !present.isEmpty
        else {
            throw unsupported("message_global_data.\(columns.joined(separator: ", ")) for \(feature)")
        }
        let clause = present.map { "(mgd.\($0) IS NOT NULL AND mgd.\($0) != 0)" }.joined(separator: " OR ")
        return ("(\(clause))", [])
    }

    static func scopeClauses(
        schema: MailIndexSchema,
        scope: MailIndexScope
    ) throws -> (String, [MailIndexBinding]) {
        var clauses: [String] = []
        var bindings: [MailIndexBinding] = []
        if let ids = scope.mailboxRowIDs {
            if ids.isEmpty {
                clauses.append("0 = 1")
            } else {
                let marks = ids.map { _ in "?" }.joined(separator: ", ")
                var membership = "m.mailbox IN (\(marks))"
                bindings += ids.map(MailIndexBinding.integer)
                if schema.hasTable("labels"),
                    schema.hasColumn("labels", "message_id"),
                    schema.hasColumn("labels", "mailbox_id")
                {
                    membership +=
                        " OR EXISTS (SELECT 1 FROM labels l WHERE l.message_id = m.ROWID AND l.mailbox_id IN (\(marks)))"
                    bindings += ids.map(MailIndexBinding.integer)
                }
                clauses.append("(\(membership))")
            }
        }
        if scope.unreadOnly {
            guard schema.hasColumn("messages", "read") else {
                throw unsupported("messages.read")
            }
            clauses.append("COALESCE(m.read, 0) = 0")
        }
        if let since = scope.since {
            clauses.append("m.date_received >= ?")
            bindings.append(.double(since.timeIntervalSince1970))
        }
        if scope.excludeDeleted, schema.hasColumn("messages", "deleted") {
            clauses.append("COALESCE(m.deleted, 0) = 0")
        }
        return (clauses.joined(separator: " AND "), bindings)
    }

    static func sortExpression(schema: MailIndexSchema, sort: MailIndexSort) throws -> String {
        switch sort {
        case .received:
            guard schema.hasColumn("messages", "date_received") else {
                throw unsupported("messages.date_received")
            }
            return "m.date_received"
        case .sent:
            guard schema.hasColumn("messages", "date_sent") else {
                throw unsupported("messages.date_sent for sorting by sent")
            }
            return "m.date_sent"
        case .display:
            guard schema.hasColumn("messages", "display_date") else {
                throw unsupported("messages.display_date for sorting by display")
            }
            return "COALESCE(m.display_date, m.date_received)"
        }
    }

    /// Assembles the WHERE clause and bindings in placeholder order.
    private static func whereParts(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        additional: (String, [MailIndexBinding])?
    ) throws -> (clauses: [String], bindings: [MailIndexBinding]) {
        var clauses: [String] = []
        var bindings: [MailIndexBinding] = []
        if let predicate {
            let (clause, predicateBindings) = try predicateClause(schema: schema, predicate: predicate)
            clauses.append(clause)
            bindings += predicateBindings
        }
        let (scopeClause, scopeBindings) = try scopeClauses(schema: schema, scope: scope)
        if !scopeClause.isEmpty {
            clauses.append(scopeClause)
        }
        bindings += scopeBindings
        if let additional {
            clauses.append(additional.0)
            bindings += additional.1
        }
        return (clauses, bindings)
    }

    static func rows(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        sort: MailIndexSort,
        limit: Int?,
        offset: Int,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Built {
        let parts = try whereParts(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        let clauses = parts.clauses
        var bindings = parts.bindings
        let sortExpression = try sortExpression(schema: schema, sort: sort)
        var sql = "SELECT \(selectList(schema: schema)) FROM messages m \(joins(schema: schema))"
        if !clauses.isEmpty {
            sql += " WHERE \(clauses.joined(separator: " AND "))"
        }
        sql += " ORDER BY \(sortExpression) DESC, m.ROWID ASC"
        if let limit {
            sql += " LIMIT ? OFFSET ?"
            bindings.append(.integer(Int64(limit)))
            bindings.append(.integer(Int64(offset)))
        }
        return Built(sql: sql, bindings: bindings)
    }

    static func count(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Built {
        let (clauses, bindings) = try whereParts(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        var sql = "SELECT COUNT(*) AS n FROM messages m \(joins(schema: schema))"
        if !clauses.isEmpty {
            sql += " WHERE \(clauses.joined(separator: " AND "))"
        }
        return Built(sql: sql, bindings: bindings)
    }

    static func conversationPage(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        sort: MailIndexSort,
        limit: Int,
        offset: Int,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Built {
        guard schema.hasColumn("messages", "conversation_id") else {
            throw unsupported("messages.conversation_id")
        }
        let parts = try whereParts(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        let clauses = parts.clauses
        var bindings = parts.bindings
        let sortExpression = try sortExpression(schema: schema, sort: sort)
        var sql =
            "SELECT m.conversation_id AS conversation_id, MAX(\(sortExpression)) AS latest "
            + "FROM messages m \(joins(schema: schema))"
        if !clauses.isEmpty {
            sql += " WHERE \(clauses.joined(separator: " AND "))"
        }
        sql += " GROUP BY m.conversation_id ORDER BY latest DESC, m.conversation_id DESC LIMIT ? OFFSET ?"
        bindings.append(.integer(Int64(limit)))
        bindings.append(.integer(Int64(offset)))
        return Built(sql: sql, bindings: bindings)
    }

    static func conversationCount(
        schema: MailIndexSchema,
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Built {
        guard schema.hasColumn("messages", "conversation_id") else {
            throw unsupported("messages.conversation_id")
        }
        let (clauses, bindings) = try whereParts(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        var sql = "SELECT COUNT(*) AS n FROM (SELECT 1 FROM messages m \(joins(schema: schema))"
        if !clauses.isEmpty {
            sql += " WHERE \(clauses.joined(separator: " AND "))"
        }
        sql += " GROUP BY m.conversation_id) AS page"
        return Built(sql: sql, bindings: bindings)
    }

    /// Every row a reference names, lowest row identifier first, as the engine's lookups order them.
    static func lookupRows(
        schema: MailIndexSchema,
        whereClause: String,
        bindings: [MailIndexBinding]
    ) -> Built {
        // Bounded: a mid:/gid: lookup names a handful of rows in any real
        // store; the cap keeps a pathological duplicate set from loading
        // the whole messages table through the low-level row reader.
        let sql =
            "SELECT \(selectList(schema: schema)) FROM messages m \(joins(schema: schema)) "
            + "WHERE \(whereClause) ORDER BY m.ROWID ASC LIMIT 1001"
        return Built(sql: sql, bindings: bindings)
    }

    /// The category predicate for one inbox view. Primary is category 0 or
    /// time-sensitive, as the engine defines it; the urgent half is dropped
    /// (and named) when this store has no is_urgent column. A view this
    /// store cannot name at all throws instead of answering empty.
    static func categoryViewClause(
        schema: MailIndexSchema,
        category: MailInboxCategory
    ) throws -> (sql: String, bindings: [MailIndexBinding], unavailable: String?) {
        switch category {
        case .all:
            return ("1 = 1", [], nil)
        case .primary:
            guard schema.hasTable("message_global_data"),
                schema.hasColumn("message_global_data", "model_category"),
                schema.hasColumn("messages", "global_message_id")
            else {
                throw unsupported("message_global_data.model_category for the primary category")
            }
            if schema.hasColumn("messages", "is_urgent") {
                return ("(mgd.model_category = 0 OR m.is_urgent = 1)", [], nil)
            }
            return (
                "(mgd.model_category = 0)",
                [],
                "This store's index has no messages.is_urgent column, so primary lists only model_category = 0 rows; time-sensitive rows in other categories are not included."
            )
        case .uncategorized:
            guard schema.hasTable("message_global_data"),
                schema.hasColumn("message_global_data", "model_category"),
                schema.hasColumn("messages", "global_message_id")
            else {
                throw unsupported("message_global_data.model_category for the uncategorized category")
            }
            return ("mgd.model_category IS NULL", [], nil)
        case .transactions, .updates, .promotions:
            guard schema.hasTable("message_global_data"),
                schema.hasColumn("message_global_data", "model_category"),
                schema.hasColumn("messages", "global_message_id"),
                let code = category.code
            else {
                throw unsupported("message_global_data.model_category for the \(category.rawValue) category")
            }
            return ("mgd.model_category = ?", [.integer(code)], nil)
        }
    }

    /// The drafts predicate: the draft flag anywhere, or a drafts-role
    /// mailbox, as the engine's `cmd_drafts` joins them. Without a flags
    /// column only the mailboxes can be named, and that is said plainly.
    static func draftsClause(
        schema: MailIndexSchema,
        draftMailboxIDs: [Int64]
    ) -> (sql: String, bindings: [MailIndexBinding], unavailable: String?) {
        var parts: [String] = []
        var bindings: [MailIndexBinding] = []
        var unavailable: String?
        if schema.hasColumn("messages", "flags") {
            parts.append("(m.flags & 64) != 0")
        } else {
            unavailable =
                "This store's index has no messages.flags column, so draft-flagged messages outside drafts-role mailboxes cannot be named; only drafts-role mailbox rows are listed."
        }
        if !draftMailboxIDs.isEmpty {
            let marks = draftMailboxIDs.map { _ in "?" }.joined(separator: ", ")
            parts.append("m.mailbox IN (\(marks))")
            bindings += draftMailboxIDs.map(MailIndexBinding.integer)
        }
        if parts.isEmpty {
            return ("0 = 1", [], unavailable)
        }
        return ("(" + parts.joined(separator: " OR ") + ")", bindings, unavailable)
    }

    static func categoryCounts(schema: MailIndexSchema, scope: MailIndexScope) throws -> Built {
        guard schema.hasTable("message_global_data"),
            schema.hasColumn("message_global_data", "model_category"),
            schema.hasColumn("messages", "global_message_id")
        else {
            throw unsupported("message_global_data.model_category")
        }
        // The engine's counts query always excludes deleted rows; the native
        // builder adds that clause only when the column exists, where the
        // engine's optional execution would have answered with no rows.
        var innerScope = scope
        innerScope.excludeDeleted = false
        let scopeParts = try scopeClauses(schema: schema, scope: innerScope)
        let scopeClause = scopeParts.0
        let bindings = scopeParts.1
        var clauses: [String] = []
        if schema.hasColumn("messages", "deleted") {
            clauses.append("COALESCE(m.deleted, 0) = 0")
        }
        if !scopeClause.isEmpty {
            clauses.append(scopeClause)
        }
        let highImpact =
            schema.hasColumn("message_global_data", "model_high_impact")
            ? "SUM(CASE WHEN mgd.model_high_impact = 1 THEN 1 ELSE 0 END)" : "0"
        let temporary =
            schema.hasColumn("message_global_data", "category_is_temporary")
            ? "SUM(CASE WHEN mgd.category_is_temporary = 1 THEN 1 ELSE 0 END)" : "0"
        let hasSubcategory = schema.hasColumn("message_global_data", "model_subcategory")
        let subcategory = hasSubcategory ? "mgd.model_subcategory" : "NULL"
        var sql =
            "SELECT mgd.model_category AS model_category, \(subcategory) AS model_subcategory, "
            + "\(highImpact) AS high_impact, \(temporary) AS temporary, COUNT(*) AS count "
            + "FROM messages m LEFT JOIN message_global_data mgd ON mgd.ROWID = m.global_message_id"
        if !clauses.isEmpty {
            sql += " WHERE \(clauses.joined(separator: " AND "))"
        }
        let groupBy = hasSubcategory ? "mgd.model_category, mgd.model_subcategory" : "mgd.model_category"
        sql += " GROUP BY \(groupBy) ORDER BY \(groupBy)"
        return Built(sql: sql, bindings: bindings)
    }
}

/// Flag colour codes and names.
///
/// Ported from MailCTL's `FLAG_COLOR_NAMES` and `decode_flag_color`
/// (engine/rows.py, Federico Viticci, MIT licensed): the palette mapping
/// is inferred, so decoded colours carry `inferred: true`. Code 0 (or no
/// colour) decodes to null, as the engine does.
enum MailFlagColor {
    static let names: [Int64: String] = [
        1: "red", 2: "orange", 3: "yellow", 4: "green",
        5: "blue", 6: "purple", 7: "gray",
    ]

    static func code(forName name: String) -> Int64? {
        names.first { $0.value == name }?.key
    }

    static func value(code: Int64?) -> Value {
        guard let code, code != 0 else { return .null }
        return .object([
            "code": .int(Int(code)),
            "name": names[code].map(Value.string) ?? .null,
            "inferred": .bool(true),
        ])
    }
}

/// The `messages.flags` bitfield decode.
///
/// Ported from MailCTL's `decode_flags` (engine/rows.py, Federico Viticci,
/// MIT licensed). Bits 2, 6, 8, and 9 are inferred; the attachment count
/// in bits 10-15 is unknown when it reads 63.
enum MailFlags {
    static func bitSet(_ flags: Int64, _ bit: Int) -> Bool {
        flags & (Int64(1) << Int64(bit)) != 0
    }

    static func decode(_ flags: Int64?) -> [String: Value] {
        let value = flags ?? 0
        let attachmentRaw = (value >> 10) & 0x3F
        let known = attachmentRaw != 63
        return [
            "read": .bool(bitSet(value, 0)),
            "answered": .bool(bitSet(value, 2)),
            "flagged": .bool(bitSet(value, 4)),
            "draft": .bool(bitSet(value, 6)),
            "forwarded": .bool(bitSet(value, 8)),
            "redirected": .bool(bitSet(value, 9)),
            "attachmentCount": .int(known ? Int(attachmentRaw) : 0),
            "attachmentCountKnown": .bool(known),
        ]
    }
}

/// Apple Intelligence category decoration and counts.
///
/// Ported from MailCTL's `decorate_category`, `derive_state`,
/// `primary_reason`, and `rollup_counts` (engine/categories.py, Federico
/// Viticci, MIT licensed). The engine's list SQL never selects the
/// business-override or sender-user-initiated inputs, so the native reads
/// supply neither and the state is never `user` from those inputs; the
/// parameters stay so the port matches the engine's shape.
enum MailCategories {
    static let typeNames: [Int64: String] = [
        0: "primary", 1: "transactions", 2: "updates", 3: "promotions",
    ]
    static let subtypeNames: [Int64: String] = [
        0: "unknown", 1: "personal", 2: "promotions", 3: "social",
        4: "transaction", 5: "news", 6: "others",
        7: "unsupported_language", 8: "system_account",
    ]
    static let subtypeRollup: [Int64: Int64] = [
        0: 0, 1: 0, 2: 3, 3: 2, 4: 1, 5: 2, 6: 2, 7: 0, 8: 2,
    ]
    static let pairingWarning = "category_pairing_unexpected"

    /// A known code as its name; an unknown code as `{code, name: null}`.
    static func codedName(code: Int64, names: [Int64: String]) -> Value {
        if let name = names[code] {
            return .string(name)
        }
        return .object(["code": .int(Int(code)), "name": .null])
    }

    static func pairingIsExpected(category: Int64?, subcategory: Int64?) -> Bool? {
        guard let category, let subcategory,
            typeNames[category] != nil, subtypeNames[subcategory] != nil
        else { return nil }
        return subtypeRollup[subcategory] == category
    }

    static func deriveState(
        modelCategory: Int64?,
        categoryIsTemporary: Bool?,
        businessOverrideCode: Int64?,
        senderUserInitiated: Bool
    ) -> String {
        if modelCategory == nil {
            return "uncategorized"
        }
        if categoryIsTemporary == true {
            return "temporary"
        }
        if businessOverrideCode != nil || senderUserInitiated {
            return "user"
        }
        return "model"
    }

    static func decorate(
        modelCategory: Int64?,
        modelSubcategory: Int64?,
        categoryIsTemporary: Bool?,
        businessOverrideCode: Int64? = nil,
        senderUserInitiated: Bool = false,
        highImpact: Bool?,
        modelVersion: Int64?
    ) -> [String: Value] {
        let state = deriveState(
            modelCategory: modelCategory,
            categoryIsTemporary: categoryIsTemporary,
            businessOverrideCode: businessOverrideCode,
            senderUserInitiated: senderUserInitiated
        )
        let effectiveCode =
            state == "user" && businessOverrideCode != nil ? businessOverrideCode : modelCategory
        var object: [String: Value] = [
            "type": modelCategory.map { codedName(code: $0, names: typeNames) } ?? .null,
            "subtype": modelSubcategory.map { codedName(code: $0, names: subtypeNames) } ?? .null,
            "state": .string(state),
            "effective": effectiveCode.map { codedName(code: $0, names: typeNames) } ?? .null,
            "model": modelCategory.map { codedName(code: $0, names: typeNames) } ?? .null,
            "highImpact": .bool(highImpact ?? false),
            "modelVersion": modelVersion.map { Value.int(Int($0)) } ?? .null,
        ]
        if pairingIsExpected(category: modelCategory, subcategory: modelSubcategory) == false {
            object["warnings"] = .array([.string(pairingWarning)])
        }
        return object
    }

    static func category(for row: MailIndexMessageRow) -> [String: Value] {
        decorate(
            modelCategory: row.modelCategory,
            modelSubcategory: row.modelSubcategory,
            categoryIsTemporary: row.categoryIsTemporary,
            highImpact: row.modelHighImpact,
            modelVersion: row.categoryModelVersion
        )
    }

    /// `category` for primary rows; `time-sensitive` for urgent rows in other types.
    static func primaryReason(modelCategory: Int64?, isUrgent: Bool?) -> String? {
        if modelCategory == 0 {
            return "category"
        }
        if isUrgent == true {
            return "time-sensitive"
        }
        return nil
    }

    /// The engine's `rollup_counts`: grouped count rows as the categories payload.
    static func rollup(rows: [MailCategoryCountRow]) -> [String: Value] {
        struct SubtypeAccumulator {
            var code: Int64?
            var count: Int64 = 0
        }
        struct TypeAccumulator {
            var code: Int64?
            var count: Int64 = 0
            var highImpact: Int64 = 0
            var temporary: Int64 = 0
            var subtypes: [SubtypeAccumulator] = []
        }
        var byType: [Int64: TypeAccumulator] = [:]
        var unknownOrder: [Int64] = []
        var uncategorized: Int64 = 0
        for row in rows {
            guard let code = row.modelCategory else {
                uncategorized += row.count
                continue
            }
            if byType[code] == nil {
                byType[code] = TypeAccumulator(code: code)
                if typeNames[code] == nil {
                    unknownOrder.append(code)
                }
            }
            byType[code]?.count += row.count
            byType[code]?.highImpact += row.highImpact
            byType[code]?.temporary += row.temporary
            byType[code]?.subtypes.append(SubtypeAccumulator(code: row.modelSubcategory, count: row.count))
        }
        let orderedCodes = typeNames.keys.sorted().filter { byType[$0] != nil } + unknownOrder.sorted()
        let categories: [Value] = orderedCodes.map { code in
            let entry = byType[code] ?? TypeAccumulator(code: code)
            return .object([
                "type": codedName(code: code, names: typeNames),
                "code": .int(Int(code)),
                "count": .int(Int(entry.count)),
                "highImpact": .int(Int(entry.highImpact)),
                "temporary": .int(Int(entry.temporary)),
                "subtypes": .array(
                    entry.subtypes.map { subtype in
                        .object([
                            "subtype": subtype.code.map { codedName(code: $0, names: subtypeNames) } ?? .null,
                            "code": subtype.code.map { Value.int(Int($0)) } ?? .null,
                            "count": .int(Int(subtype.count)),
                        ])
                    }
                ),
            ])
        }
        let total = byType.values.reduce(uncategorized) { $0 + $1.count }
        return [
            "categories": .array(categories),
            "uncategorized": .int(Int(uncategorized)),
            "total": .int(Int(total)),
        ]
    }
}

/// The follow-up window on a message, as the engine's `follow_up_window` shapes it.
enum MailFollowUp {
    static func value(start: Date?, end: Date?) -> Value? {
        guard start != nil || end != nil else { return nil }
        return .object([
            "start": start.map { Value.string($0.formatted(.iso8601)) } ?? .null,
            "end": end.map { Value.string($0.formatted(.iso8601)) } ?? .null,
        ])
    }
}

/// Generated-summary blob decoding.
///
/// Ported from MailCTL's `decode_generated_summary` and helpers
/// (engine/intelligence.py, Federico Viticci, MIT licensed): the blob is a
/// plist, often an NSKeyedArchiver whose top line and synopsis may sit under
/// flat `generatedSummary.*` keys, a nested `generatedSummary` dictionary,
/// or a `root` dictionary, with NSAttributedString leaves. An undecodable
/// blob decodes to no top line and no synopsis, as the engine's does.
enum MailSummaries {
    static func decode(_ blob: Data?) -> (topLine: String?, synopsis: String?) {
        guard let blob,
            let plist = try? PropertyListSerialization.propertyList(from: blob, format: nil)
        else { return (nil, nil) }
        let resolved: Any?
        if let dict = plist as? [String: Any], dict["$objects"] != nil || dict["$top"] != nil {
            resolved = MailPlists.walkKeyedArchiver(dict)
        } else {
            resolved = plist
        }
        guard let dict = resolved as? [String: Any] else { return (nil, nil) }
        var topLine = dict["generatedSummary.topLine"]
        var synopsis = dict["generatedSummary.synopsis"]
        if let nested = dict["generatedSummary"] as? [String: Any] {
            if topLine == nil {
                topLine = nested["topLine"] ?? nested["generatedSummary.topLine"]
            }
            if synopsis == nil {
                synopsis = nested["synopsis"] ?? nested["generatedSummary.synopsis"]
            }
        }
        if let root = dict["root"] as? [String: Any] {
            if topLine == nil {
                topLine = root["topLine"] ?? root["generatedSummary.topLine"]
            }
            if synopsis == nil {
                synopsis = root["synopsis"] ?? root["generatedSummary.synopsis"]
            }
        }
        return (text(topLine), text(synopsis))
    }

    private static func text(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "$null" {
                return nil
            }
            return string
        }
        if let dict = value as? [String: Any] {
            if let nested = dict["NSString"] {
                return text(nested)
            }
            if let nested = dict["NS.string"] {
                return text(nested)
            }
            return nil
        }
        if let number = value as? NSNumber {
            return "\(number)"
        }
        return "\(value)"
    }
}

/// A message reference in any of the forms the tools accept.
///
/// Ported from MailCTL's `_parse_ref` (engine/commands_reads.py, Federico
/// Viticci, MIT licensed), plus the native Envelope @id and the `rowid:`
/// spelling the native reader uses for rows with no home mailbox. A bare
/// number is a message row id, never a conversation id.
enum MailMessageRef: Equatable, Sendable {
    case envelope(Envelope.Message.Identifier)
    case rowID(Int64)
    case mid(String)
    case gid(Int64)
    case conv(Int64)

    /// Whether this reference can name more than one row (mid: and gid: can).
    var isMultiMatch: Bool {
        switch self {
        case .mid, .gid: true
        case .envelope, .rowID, .conv: false
        }
    }

    static func parse(_ raw: String) -> MailMessageRef? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("mid:") {
            let value = String(text.dropFirst(4))
            return value.isEmpty ? nil : .mid(value)
        }
        if text.hasPrefix("gid:") {
            guard let value = signedInt64(String(text.dropFirst(4))) else { return nil }
            return .gid(value)
        }
        if text.hasPrefix("conv:") {
            guard let value = signedInt64(String(text.dropFirst(5))) else { return nil }
            return .conv(value)
        }
        if text.hasPrefix("rowid:") {
            guard let value = signedInt64(String(text.dropFirst(6))) else { return nil }
            return .rowID(value)
        }
        if let identifier = Envelope.Message.Identifier(text) {
            return .envelope(identifier)
        }
        if !text.isEmpty, text.allSatisfy(\.isNumber) {
            guard let value = Int64(text) else { return nil }
            return .rowID(value)
        }
        return nil
    }

    /// A signed decimal integer within SQLite's signed 64-bit range.
    private static func signedInt64(_ text: String) -> Int64? {
        let digits = text.hasPrefix("-") || text.hasPrefix("+") ? String(text.dropFirst()) : text
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        return Int64(text)
    }
}

/// One index message row with every Tier B column this store records.
///
/// Shaped like the engine's `message_row` (engine/rows.py) in the native
/// @id idiom Tier A established: the @id is `store:mailbox:row`, sender is
/// `{email}`, and widths follow the engine's minimal/standard/full split.
struct MailIndexMessageRow: Sendable, Equatable {
    let rowID: Int64
    let storeName: String
    let mailboxRowID: Int64?
    let mailboxURL: String?
    let subject: String?
    let senderAddress: String?
    let senderComment: String?
    let dateReceived: Date?
    let dateSent: Date?
    let displayDate: Date?
    let readInt: Int64?
    let flaggedInt: Int64?
    let flagsInt: Int64?
    let flagColorCode: Int64?
    let isUrgent: Bool?
    let deletedFlag: Bool?
    let conversationID: Int64?
    let globalMessageID: Int64?
    let messageIDHash: String?
    let messageIDHeader: String?
    let unsubscribeTypeCode: Int64?
    let size: Int64?
    let typeCode: Int64?
    let remoteID: String?
    let documentID: String?
    let previewText: String?
    let subjectPrefix: String?
    let modelCategory: Int64?
    let modelSubcategory: Int64?
    let categoryIsTemporary: Bool?
    let categoryModelVersion: Int64?
    let modelHighImpact: Bool?
    let generatedSummaryRef: Int64?
    let followUpStart: Date?
    let followUpEnd: Date?
    let readLaterDate: Date?
    let sendLaterDate: Date?

    init(dict: [String: MailIndexValue], storeName: String) {
        func int(_ key: String) -> Int64? { dict[key]?.int64Value }
        func text(_ key: String) -> String? { dict[key]?.textValue }
        func date(_ key: String) -> Date? { dict[key]?.doubleValue.map { Date(timeIntervalSince1970: $0) } }
        func flag(_ key: String) -> Bool? { int(key).map { $0 != 0 } }

        rowID = int("id") ?? 0
        self.storeName = storeName
        mailboxRowID = int("mailbox")
        mailboxURL = text("mailbox_url")
        // The subjects table holds the text; a store that keeps the subject
        // inline in messages.subject reads as text there instead.
        subject = text("subject_text") ?? text("subject_fk")
        senderAddress = text("sender_address")
        senderComment = text("sender_comment")
        dateReceived = date("date_received")
        dateSent = date("date_sent")
        displayDate = date("display_date")
        readInt = int("read")
        flaggedInt = int("flagged")
        flagsInt = int("flags")
        flagColorCode = int("flag_color")
        isUrgent = flag("is_urgent")
        deletedFlag = flag("deleted")
        conversationID = int("conversation_id")
        globalMessageID = int("global_message_id")
        messageIDHash = text("message_id") ?? int("message_id").map { "\($0)" }
        messageIDHeader = text("message_id_header")
        unsubscribeTypeCode = int("unsubscribe_type")
        size = int("size")
        typeCode = int("type")
        remoteID = text("remote_id")
        documentID = Self.documentIDText(dict["document_id"])
        previewText = text("preview_text")
        subjectPrefix = text("subject_prefix")
        modelCategory = int("model_category")
        modelSubcategory = int("model_subcategory")
        categoryIsTemporary = flag("category_is_temporary")
        categoryModelVersion = int("category_model_version")
        modelHighImpact = flag("model_high_impact")
        generatedSummaryRef = int("generated_summary")
        followUpStart = date("follow_up_start_date")
        followUpEnd = date("follow_up_end_date")
        readLaterDate = date("read_later_date")
        sendLaterDate = date("send_later_date")
    }

    /// The reference other tools accept for this row.
    var idText: String {
        if let mailboxRowID {
            return "\(storeName):\(mailboxRowID):\(rowID)"
        }
        return "rowid:\(rowID)"
    }

    /// Read state, from the read column or the flags bitfield, as the engine derives it.
    var isRead: Bool? {
        var read: Bool?
        if let readInt {
            read = readInt != 0
        }
        if let flagsInt, MailFlags.bitSet(flagsInt, 0) {
            read = true
        }
        return read
    }

    /// Flagged state, from the flagged column or the flags bitfield.
    var flaggedValue: Bool? {
        var flagged: Bool?
        if let flaggedInt {
            flagged = flaggedInt != 0
        }
        if let flagsInt, MailFlags.bitSet(flagsInt, 4) {
            flagged = true
        }
        return flagged
    }

    func value(forFields fields: MailSearchFields) -> Value {
        var object: [String: Value] = [
            "@id": .string(idText),
            "subject": subject.map(Value.string) ?? .null,
            "sender": ["email": senderAddress.map(Value.string) ?? .null],
            "dateReceived": dateReceived.map { Value.string($0.formatted(.iso8601)) } ?? .null,
            "isRead": isRead.map(Value.bool) ?? .null,
            "flagged": flaggedValue.map(Value.bool) ?? .null,
            "conversationId": conversationID.map { Value.int(Int($0)) } ?? .null,
            "threadRef": conversationID.map { Value.string("conv:\($0)") } ?? .null,
        ]
        if fields == .minimal {
            return .object(object)
        }
        object["mailbox"] = mailboxRowID.map { Value.string("\(storeName):\($0)") } ?? .null
        object["messageID"] = messageIDHash.map(Value.string) ?? .null
        object["messageIDHeader"] = messageIDHeader.map(Value.string) ?? .null
        object["globalMessageId"] = globalMessageID.map { Value.int(Int($0)) } ?? .null
        object["dateSent"] = dateSent.map { Value.string($0.formatted(.iso8601)) } ?? .null
        object["flagColor"] = MailFlagColor.value(code: flagColorCode)
        object["timeSensitive"] = .bool(isUrgent ?? false)
        object["highImpact"] = .bool(modelHighImpact ?? false)
        object["category"] = .object(MailCategories.category(for: self))
        object["preview"] = previewText.map(Value.string) ?? .null
        object["deepLink"] = Self.deepLink(messageIDHeader: messageIDHeader).map(Value.string) ?? .null
        object["subjectPrefix"] = subjectPrefix.map(Value.string) ?? .null
        let flagsDecoded = MailFlags.decode(flagsInt)
        object["answered"] = flagsDecoded["answered"] ?? .bool(false)
        object["draft"] = flagsDecoded["draft"] ?? .bool(false)
        object["forwarded"] = flagsDecoded["forwarded"] ?? .bool(false)
        object["attachmentCount"] = flagsDecoded["attachmentCount"] ?? .int(0)
        object["attachmentCountKnown"] = flagsDecoded["attachmentCountKnown"] ?? .bool(false)
        if fields == .full {
            object["mailboxURL"] = mailboxURL.map(Value.string) ?? .null
            object["displayDate"] = displayDate.map { Value.string($0.formatted(.iso8601)) } ?? .null
            object["size"] = size.map { Value.int(Int($0)) } ?? .null
            object["deleted"] = .bool(deletedFlag ?? false)
            object["documentId"] = documentID.map(Value.string) ?? .null
            object["remoteId"] = remoteID.map(Value.string) ?? .null
            object["unsubscribe"] = Self.unsubscribeValue(code: unsubscribeTypeCode)
            object["type"] =
                typeCode.map {
                    Value.object(["code": .int(Int($0)), "name": .null])
                } ?? .null
            object["flags"] = .object(flagsDecoded)
            object["followUp"] = MailFollowUp.value(start: followUpStart, end: followUpEnd) ?? .null
            if let reason = MailCategories.primaryReason(modelCategory: modelCategory, isUrgent: isUrgent) {
                object["primaryReason"] = .string(reason)
            }
        }
        return .object(object)
    }

    /// The engine's full-row unsubscribe decode (engine/rows.py), distinct from
    /// the unsubscribe tool's own Tier C shape.
    static func unsubscribeValue(code: Int64?) -> Value {
        guard let code else { return .null }
        let bits = Int(code)
        var kinds: [String] = []
        if bits & 1 != 0 { kinds.append("mailto") }
        if bits & 2 != 0 { kinds.append("http") }
        if bits & 4 != 0 { kinds.append("oneClick") }
        return .object([
            "code": .int(bits),
            "mailto": .bool(bits & 1 != 0),
            "http": .bool(bits & 2 != 0),
            "oneClick": .bool(bits & 4 != 0),
            "kinds": .array(kinds.map(Value.string)),
            "usable": .bool(bits != 0),
        ])
    }

    /// The document id as text: a 16-byte UUID uppercased, else hex, as the engine writes it.
    static func documentIDText(_ value: MailIndexValue?) -> String? {
        guard let value else { return nil }
        if let blob = value.blobValue {
            let hex = blob.map { String(format: "%02X", $0) }.joined()
            guard blob.count == 16 else { return hex }
            return [
                hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4),
                hex.dropFirst(16).prefix(4), hex.dropFirst(20),
            ].joined(separator: "-")
        }
        if let text = value.textValue {
            return text
        }
        return value.int64Value.map { "\($0)" }
    }

    /// The `message://` deep link for a Message-ID header, as the engine builds it.
    static func deepLink(messageIDHeader: String?) -> String? {
        guard let header = messageIDHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
            !header.isEmpty
        else { return nil }
        let unbracketed =
            header.hasPrefix("<") && header.hasSuffix(">") ? String(header.dropFirst().dropLast()) : header
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~@."
        )
        guard let encoded = unbracketed.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return "message://" + encoded
    }
}

/// One index recipient row.
struct MailRecipientRow: Sendable, Equatable {
    let address: String?
    let comment: String?
    let typeCode: Int64?
    let position: Int64?
}

/// Recipient type codes (engine/rows.py `RECIPIENT_TYPES`).
enum MailRecipientType {
    static func name(code: Int64) -> String? {
        switch code {
        case 0: "to"
        case 1: "cc"
        case 2: "bcc"
        default: nil
        }
    }
}

/// The server_messages row for one message.
struct MailServerState: Sendable, Equatable {
    let junkLevel: Int64?
    let draft: Bool?
    let forwarded: Bool?
    let redirected: Bool?
    let remoteID: String?
}

/// One index calendar event row.
struct MailEventRow: Sendable, Equatable {
    let start: Date?
    let end: Date?
    let location: String?
    let allDay: Bool
    let uid: String?
    let responseRequested: Bool
}

/// A read-only connection to the Envelope Index, opened directly.
///
/// Envelope resolves the index at `<Mail folder>/V<n>/MailData/Envelope Index`
/// and reads it read-only inside the scoped Mail folder grant; this reader
/// opens the same file the same way (`mode=ro`, never `immutable=1`, so the
/// write-ahead log Mail has not checkpointed is still read), the way
/// `NotesIDTable` reads the Notes database for the flags TopoText lacks.
/// Like Envelope it refuses a non-WAL index and never waits on Mail's locks
/// (busy timeout zero), and connections are held only for one tool call.
///
/// The schema is probed at open: the tables and columns Envelope itself
/// requires must be present, and every later query is built only from the
/// optional columns this store records.
final class MailIndexReader {
    /// The index file, such as `~/Library/Mail/V10/MailData/Envelope Index`.
    let indexURL: URL
    /// The store directory, such as `~/Library/Mail/V10`.
    let versionURL: URL
    /// The store directory name, such as `V10`.
    var storeName: String { versionURL.lastPathComponent }
    /// The tables and columns this store's index has.
    let schema: MailIndexSchema
    /// Whether this reader fell back to a cloned read-only snapshot because
    /// Apple Mail held a lock on the live Envelope Index.
    let isSnapshot: Bool

    private var connection: OpaquePointer?
    private var snapshotDirectory: URL?

    private struct FileSignature: Equatable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    init(indexURL: URL) throws {
        self.indexURL = indexURL
        versionURL = indexURL.deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            throw MailIndexError.indexNotReadable("no Envelope Index exists at \(indexURL.path)")
        }
        do {
            let opened = try Self.openAndValidate(at: indexURL)
            self.connection = opened.connection
            self.schema = opened.schema
            self.isSnapshot = false
            self.snapshotDirectory = nil
        } catch let error as MailIndexError where Self.isLockError(error) {
            let (snapshotDir, clonedURL) = try Self.createSnapshot(of: indexURL)
            do {
                let opened = try Self.openAndValidate(at: clonedURL, allowRecovery: true)
                self.connection = opened.connection
                self.schema = opened.schema
                self.isSnapshot = true
                self.snapshotDirectory = snapshotDir
            } catch {
                try? FileManager.default.removeItem(at: snapshotDir)
                throw MailIndexError.indexNotReadable(
                    "Envelope Index is busy and the snapshot fallback failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private static func isLockError(_ error: MailIndexError) -> Bool {
        switch error {
        case .databaseBusy:
            return true
        case .indexNotReadable(let detail):
            let lowered = detail.lowercased()
            return lowered.contains("locked") || lowered.contains("busy")
                || lowered.contains("readonly") || lowered.contains("read-only")
                || lowered.contains("unable to open")
        default:
            return false
        }
    }

    private static func openAndValidate(
        at url: URL,
        allowRecovery: Bool = false
    ) throws -> (connection: OpaquePointer, schema: MailIndexSchema) {
        // Live Mail reads use a read-only URI (never immutable, which would skip
        // the WAL). Private snapshots copied to temporaryDirectory without `-shm`
        // open read-write so SQLite can recover the copied `-wal` into a private
        // `-shm`, then immediately lock down with `PRAGMA query_only = ON`.
        let uri = allowRecovery ? url.absoluteString : (url.absoluteString + "?mode=ro")
        var connection: OpaquePointer?
        let accessFlag = allowRecovery ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        let flags = Int32(accessFlag | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_URI)
        let rc = sqlite3_open_v2(uri, &connection, flags, nil)
        guard rc == SQLITE_OK else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(connection)
            throw MailIndexError.indexNotReadable(message)
        }
        guard let connection else {
            throw MailIndexError.indexNotReadable("sqlite3_open_v2 returned no connection")
        }
        sqlite3_busy_timeout(connection, 300)
        do {
            if allowRecovery {
                // Force WAL recovery before setting query_only so SQLite can build the
                // private -shm index for the copied -wal without failing SQLITE_READONLY_RECOVERY.
                _ = try rows(connection: connection, sql: "PRAGMA journal_mode", bindings: [])
            }
            _ = try rows(connection: connection, sql: "PRAGMA query_only = ON", bindings: [])
            let journal = try rows(
                connection: connection,
                sql: "PRAGMA journal_mode",
                bindings: []
            ).first
            let mode = journal?["journal_mode"]?.textValue
            guard mode == "wal" else {
                throw MailIndexError.indexNotReadable(
                    "the Envelope Index is in \(mode ?? "an unknown") journal mode, not WAL, so the direct reader refuses to open it"
                )
            }
            let loadedSchema = try loadSchema(connection: connection, cacheKey: allowRecovery ? nil : url.path)
            try requireEnvelopeSchema(loadedSchema)
            return (connection, loadedSchema)
        } catch {
            sqlite3_close(connection)
            throw error
        }
    }

    private static func fileSignature(at url: URL) -> FileSignature? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileSignature(
            inode: UInt64(info.st_ino),
            size: info.st_size,
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec,
            ctimeSec: info.st_ctimespec.tv_sec,
            ctimeNsec: info.st_ctimespec.tv_nsec
        )
    }

    private static func cloneOrCopy(from src: URL, to dst: URL) throws {
        if Darwin.clonefile(src.path, dst.path, 0) == 0 {
            return
        }
        try FileManager.default.copyItem(at: src, to: dst)
    }

    static func createSnapshot(of indexURL: URL) throws -> (directory: URL, clonedIndexURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-mail-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("Envelope Index")
        let walSrc = indexURL.deletingLastPathComponent()
            .appendingPathComponent(indexURL.lastPathComponent + "-wal")
        let walDest = dir.appendingPathComponent("Envelope Index-wal")
        let before = (fileSignature(at: indexURL), fileSignature(at: walSrc))
        do {
            try cloneOrCopy(from: indexURL, to: dest)
            if before.1 != nil {
                try cloneOrCopy(from: walSrc, to: walDest)
            }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw MailIndexError.indexNotReadable(
                "Envelope Index is busy and could not be snapshotted: \(error.localizedDescription)"
            )
        }
        let after = (fileSignature(at: indexURL), fileSignature(at: walSrc))
        guard before.0 == after.0 && before.1 == after.1 else {
            try? FileManager.default.removeItem(at: dir)
            throw MailIndexError.indexNotReadable(
                "Mail changed its database during the snapshot; retry the read"
            )
        }
        return (dir, dest)
    }

    func close() {
        if let connection {
            sqlite3_close(connection)
            self.connection = nil
        }
        if let snapshotDirectory {
            try? FileManager.default.removeItem(at: snapshotDirectory)
            self.snapshotDirectory = nil
        }
    }

    deinit {
        close()
    }

    // MARK: - Schema

    /// The columns Envelope itself reads; a store without them is not an Envelope Index.
    private static func requireEnvelopeSchema(_ schema: MailIndexSchema) throws {
        let required: [(String, [String])] = [
            ("messages", ["mailbox", "subject", "sender", "date_received", "read", "message_id"]),
            ("mailboxes", ["url"]),
            ("subjects", ["subject"]),
            ("addresses", ["address"]),
        ]
        for (table, columns) in required {
            guard schema.hasTable(table) else {
                throw MailIndexError.unsupportedSchema("the \(table) table is missing")
            }
            for column in columns where !schema.hasColumn(table, column) {
                throw MailIndexError.unsupportedSchema("\(table).\(column) is missing")
            }
        }
    }

    private struct CachedSchemaEntry {
        let schemaVersion: Int64
        let schema: MailIndexSchema
    }

    private static let schemaCache = OSAllocatedUnfairLock(initialState: [String: CachedSchemaEntry]())

    private static func loadSchema(connection: OpaquePointer, cacheKey: String?) throws -> MailIndexSchema {
        let version: Int64? =
            if cacheKey != nil {
                (try? rows(connection: connection, sql: "PRAGMA schema_version", bindings: []))?
                    .first?["schema_version"]?.int64Value
            } else {
                nil
            }
        if let cacheKey, let version,
            let cached = schemaCache.withLock({ $0[cacheKey] }),
            cached.schemaVersion == version
        {
            return cached.schema
        }
        let tables = try rows(
            connection: connection,
            sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
            bindings: []
        ).compactMap { $0["name"]?.textValue }
        var map: [String: [String]] = [:]
        for table in tables {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            map[table] = try rows(
                connection: connection,
                sql: "PRAGMA table_info(\"\(escaped)\")",
                bindings: []
            ).compactMap { $0["name"]?.textValue }
        }
        let loaded = MailIndexSchema(tables: map)
        if let cacheKey, let version {
            schemaCache.withLock { cache in
                if cache.count >= 16 { cache.removeAll() }
                cache[cacheKey] = CachedSchemaEntry(schemaVersion: version, schema: loaded)
            }
        }
        return loaded
    }

    /// Which Tier B reads this store's schema supports.
    func features() -> MailIndexFeatures {
        MailIndexFeatures.make(schema: schema)
    }

    /// The store UUID from the properties table, when the index records one.
    func storeUUID() -> String? {
        guard schema.hasTable("properties"),
            schema.hasColumn("properties", "key"),
            schema.hasColumn("properties", "value"),
            let row = try? query("SELECT value FROM properties WHERE key = ?", [.text("UUID")]).first
        else { return nil }
        if let text = row["value"]?.textValue {
            return text.isEmpty ? nil : text
        }
        if let blob = row["value"]?.blobValue {
            let text = String(decoding: blob, as: UTF8.self)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    // MARK: - Queries

    private func query(_ sql: String, _ bindings: [MailIndexBinding]) throws -> [[String: MailIndexValue]] {
        guard let connection else {
            throw MailIndexError.queryFailed("the index connection is closed")
        }
        return try Self.rows(connection: connection, sql: sql, bindings: bindings)
    }

    private func run(_ built: MailIndexQuery.Built) throws -> [[String: MailIndexValue]] {
        try query(built.sql, built.bindings)
    }

    private func mapRows(_ dicts: [[String: MailIndexValue]]) -> [MailIndexMessageRow] {
        dicts.map { MailIndexMessageRow(dict: $0, storeName: storeName) }
    }

    private func scalarCount(_ sql: String, _ bindings: [MailIndexBinding] = []) throws -> Int {
        Int(try query(sql, bindings).first?["n"]?.int64Value ?? 0)
    }

    /// One message by row identifier, whatever mailbox it sits in now.
    func row(forRowID rowID: Int64) throws -> MailIndexMessageRow? {
        let built = MailIndexQuery.lookupRows(
            schema: schema,
            whereClause: "m.ROWID = ?",
            bindings: [.integer(rowID)]
        )
        return mapRows(try run(built)).first
    }

    /// Every row a reference names, lowest row identifier first.
    ///
    /// A conv: reference names a conversation, not rows to resolve here; the
    /// thread tool handles it before calling this, so it resolves to no rows.
    func rows(for reference: MailMessageRef) throws -> [MailIndexMessageRow] {
        switch reference {
        case .envelope(let identifier):
            guard let row = try row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else { return [] }
            return [row]
        case .rowID(let rowID):
            return try row(forRowID: rowID).map { [$0] } ?? []
        case .gid(let globalID):
            guard schema.hasColumn("messages", "global_message_id") else {
                throw MailIndexQuery.unsupported("messages.global_message_id for gid: references")
            }
            let built = MailIndexQuery.lookupRows(
                schema: schema,
                whereClause: "m.global_message_id = ?",
                bindings: [.integer(globalID)]
            )
            return mapRows(try run(built))
        case .mid(let header):
            guard schema.hasTable("message_global_data"),
                schema.hasColumn("message_global_data", "message_id_header"),
                schema.hasColumn("messages", "global_message_id")
            else {
                throw MailIndexQuery.unsupported("message_global_data.message_id_header for mid: references")
            }
            let alt =
                header.hasPrefix("<") && header.hasSuffix(">") ? String(header.dropFirst().dropLast()) : "<\(header)>"
            let built = MailIndexQuery.lookupRows(
                schema: schema,
                whereClause: "mgd.message_id_header IN (?, ?)",
                bindings: [.text(header), .text(alt)]
            )
            return mapRows(try run(built))
        case .conv:
            return []
        }
    }

    /// Direct SQLite lookup of messages matching any `message_id` hash
    /// (string or integer form), chunked to stay within SQLite bind limits.
    func rows(forMessageIDHashes hashes: Set<String>) throws -> [MailIndexMessageRow] {
        guard !hashes.isEmpty else { return [] }
        var bindings: [MailIndexBinding] = []
        var seenText = Set<String>()
        var seenInt = Set<Int64>()
        for raw in hashes {
            for alias in MailRemindMe.aliases(for: raw) {
                if seenText.insert(alias).inserted {
                    bindings.append(.text(alias))
                }
                if let intVal = Int64(alias), seenInt.insert(intVal).inserted {
                    bindings.append(.integer(intVal))
                }
            }
        }
        guard !bindings.isEmpty else { return [] }
        let chunkSize = 400
        var collected: [MailIndexMessageRow] = []
        var seenRowIDs = Set<Int64>()
        var start = 0
        while start < bindings.count {
            let end = min(start + chunkSize, bindings.count)
            let chunk = Array(bindings[start ..< end])
            let marks = chunk.map { _ in "?" }.joined(separator: ", ")
            let built = MailIndexQuery.lookupRows(
                schema: schema,
                whereClause: "m.message_id IN (\(marks))",
                bindings: chunk
            )
            for row in mapRows(try run(built)) where seenRowIDs.insert(row.rowID).inserted {
                collected.append(row)
            }
            start = end
        }
        return collected
    }

    /// Throws when a list predicate or sort needs a column this store lacks.
    func requireListSupport(predicate: MailIndexListPredicate, sort: MailIndexSort) throws {
        _ = try MailIndexQuery.predicateClause(schema: schema, predicate: predicate)
        _ = try MailIndexQuery.sortExpression(schema: schema, sort: sort)
    }

    func listRows(
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        sort: MailIndexSort,
        limit: Int,
        offset: Int,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> [MailIndexMessageRow] {
        let built = try MailIndexQuery.rows(
            schema: schema,
            predicate: predicate,
            scope: scope,
            sort: sort,
            limit: limit,
            offset: offset,
            additional: additional
        )
        return mapRows(try run(built))
    }

    func listCount(
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Int {
        let built = try MailIndexQuery.count(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        return try scalarCount(built.sql, built.bindings)
    }

    /// One page of conversation identifiers (nil for the no-conversation group).
    func conversationPage(
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        sort: MailIndexSort,
        limit: Int,
        offset: Int,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> [Int64?] {
        let built = try MailIndexQuery.conversationPage(
            schema: schema,
            predicate: predicate,
            scope: scope,
            sort: sort,
            limit: limit,
            offset: offset,
            additional: additional
        )
        return try run(built).map { $0["conversation_id"]?.int64Value }
    }

    func conversationCount(
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> Int {
        let built = try MailIndexQuery.conversationCount(
            schema: schema,
            predicate: predicate,
            scope: scope,
            additional: additional
        )
        return try scalarCount(built.sql, built.bindings)
    }

    /// Every matching row inside one page of conversations, newest first,
    /// capped at `maximumThreadRows` (one extra row fetched to say so): a
    /// page of 500 conversations with giant threads must not materialise
    /// unbounded rows, and truncation is reported, never silent.
    static let maximumThreadRows = 10_000

    func rowsInConversations(
        _ conversations: [Int64?],
        predicate: MailIndexListPredicate?,
        scope: MailIndexScope,
        sort: MailIndexSort,
        additional: (String, [MailIndexBinding])? = nil
    ) throws -> (rows: [MailIndexMessageRow], truncated: Bool) {
        guard !conversations.isEmpty else { return ([], false) }
        var clauses: [String] = []
        var bindings: [MailIndexBinding] = []
        let ids = conversations.compactMap { $0 }
        if !ids.isEmpty {
            let marks = ids.map { _ in "?" }.joined(separator: ", ")
            clauses.append("m.conversation_id IN (\(marks))")
            bindings += ids.map(MailIndexBinding.integer)
        }
        if conversations.contains(nil) {
            clauses.append("m.conversation_id IS NULL")
        }
        let conversationClause = "(" + clauses.joined(separator: " OR ") + ")"
        var combined = conversationClause
        if let additional {
            combined = "(\(conversationClause) AND (\(additional.0)))"
            bindings += additional.1
        }
        let built = try MailIndexQuery.rows(
            schema: schema,
            predicate: predicate,
            scope: scope,
            sort: sort,
            limit: Self.maximumThreadRows + 1,
            offset: 0,
            additional: (combined, bindings)
        )
        var rows = mapRows(try run(built))
        let truncated = rows.count > Self.maximumThreadRows
        if truncated { rows.removeLast(rows.count - Self.maximumThreadRows) }
        return (rows, truncated)
    }

    /// Every message in one conversation, newest first, capped like
    /// `rowsInConversations` at `maximumThreadRows` fetched rows.
    func conversationRows(conversationID: Int64) throws -> (rows: [MailIndexMessageRow], truncated: Bool) {
        let built = try MailIndexQuery.rows(
            schema: schema,
            predicate: nil,
            scope: MailIndexScope(mailboxRowIDs: nil, unreadOnly: false, since: nil, excludeDeleted: false),
            sort: .received,
            limit: Self.maximumThreadRows + 1,
            offset: 0,
            additional: ("m.conversation_id = ?", [.integer(conversationID)])
        )
        var rows = mapRows(try run(built))
        let truncated = rows.count > Self.maximumThreadRows
        if truncated { rows.removeLast(rows.count - Self.maximumThreadRows) }
        return (rows, truncated)
    }

    /// Grouped category counts for `mail_categories`.
    func categoryCountRows(scope: MailIndexScope) throws -> [MailCategoryCountRow] {
        let built = try MailIndexQuery.categoryCounts(schema: schema, scope: scope)
        return try run(built).map { row in
            MailCategoryCountRow(
                modelCategory: row["model_category"]?.int64Value,
                modelSubcategory: row["model_subcategory"]?.int64Value,
                highImpact: row["high_impact"]?.int64Value ?? 0,
                temporary: row["temporary"]?.int64Value ?? 0,
                count: row["count"]?.int64Value ?? 0
            )
        }
    }

    /// Messages Mail keeps only in read_later_date, under the caller's scope,
    /// capped at `maximumReadLaterRows` fetched rows (truncation reported).
    static let maximumReadLaterRows = 10_000

    func readLaterRows(scope: MailIndexScope) throws -> (rows: [MailIndexMessageRow], truncated: Bool) {
        let built = try MailIndexQuery.rows(
            schema: schema,
            predicate: .readLater,
            scope: scope,
            sort: .received,
            limit: Self.maximumReadLaterRows + 1,
            offset: 0
        )
        var rows = mapRows(try run(built))
        let truncated = rows.count > Self.maximumReadLaterRows
        if truncated { rows.removeLast(rows.count - Self.maximumReadLaterRows) }
        return (rows, truncated)
    }

    /// The index unsubscribe_type for one message.
    func unsubscribeType(messageRowID: Int64) throws -> MailUnsubscribe.IndexType {
        guard schema.hasColumn("messages", "unsubscribe_type") else { return .notExposed }
        let rows = try query(
            "SELECT unsubscribe_type FROM messages WHERE ROWID = ?",
            [.integer(messageRowID)]
        )
        guard let row = rows.first else { return .notExposed }
        return .value(row["unsubscribe_type"]?.int64Value)
    }

    /// The attachments table rows for one message: attachment_id and name.
    func attachmentRows(messageRowID: Int64) throws -> [(partID: String, name: String?)] {
        guard schema.hasTable("attachments"),
            schema.hasColumn("attachments", "attachment_id"),
            schema.hasColumn("attachments", "message")
        else { return [] }
        let nameColumn = schema.hasColumn("attachments", "name") ? "name" : "NULL AS name"
        let rows = try query(
            "SELECT attachment_id, \(nameColumn) FROM attachments WHERE message = ? ORDER BY ROWID",
            [.integer(messageRowID)]
        )
        return rows.compactMap { row in
            guard let partID = row["attachment_id"]?.textValue ?? row["attachment_id"]?.int64Value.map({ "\($0)" })
            else { return nil }
            return (partID, row["name"]?.textValue)
        }
    }

    /// Label mailbox rows per message, for the rows named.
    func labels(forRowIDs rowIDs: [Int64]) throws -> [Int64: [Int64]] {
        guard !rowIDs.isEmpty,
            schema.hasTable("labels"),
            schema.hasColumn("labels", "message_id"),
            schema.hasColumn("labels", "mailbox_id")
        else { return [:] }
        let marks = rowIDs.map { _ in "?" }.joined(separator: ", ")
        let dicts = try query(
            "SELECT message_id, mailbox_id FROM labels WHERE message_id IN (\(marks)) ORDER BY ROWID",
            rowIDs.map(MailIndexBinding.integer)
        )
        var out: [Int64: [Int64]] = [:]
        for dict in dicts {
            guard let messageID = dict["message_id"]?.int64Value,
                let mailboxID = dict["mailbox_id"]?.int64Value
            else { continue }
            out[messageID, default: []].append(mailboxID)
        }
        return out
    }

    /// Index recipients for one message, in stored position order.
    func recipients(messageRowID: Int64) throws -> [MailRecipientRow] {
        guard schema.hasTable("recipients"),
            schema.hasColumn("recipients", "message"),
            schema.hasColumn("recipients", "type"),
            schema.hasColumn("recipients", "address")
        else { return [] }
        let positionColumn = schema.hasColumn("recipients", "position") ? "r.position" : "0"
        let hasAddresses = schema.hasTable("addresses") && schema.hasColumn("addresses", "address")
        let addressJoin = hasAddresses ? "LEFT JOIN addresses a ON a.ROWID = r.address" : ""
        let addressColumn = hasAddresses ? "a.address" : "NULL"
        let commentColumn = hasAddresses && schema.hasColumn("addresses", "comment") ? "a.comment" : "NULL"
        let dicts = try query(
            """
            SELECT r.type AS type, \(positionColumn) AS position, \(addressColumn) AS address, \
            \(commentColumn) AS comment FROM recipients r \(addressJoin) \
            WHERE r.message = ? ORDER BY position
            """,
            [.integer(messageRowID)]
        )
        return dicts.map { dict in
            MailRecipientRow(
                address: dict["address"]?.textValue,
                comment: dict["comment"]?.textValue,
                typeCode: dict["type"]?.int64Value,
                position: dict["position"]?.int64Value
            )
        }
    }

    /// Rich links Mail recorded for one global message id.
    func richLinks(globalMessageID: Int64?) throws -> [(title: String?, url: String?)] {
        guard let globalMessageID,
            schema.hasTable("rich_links"),
            schema.hasTable("message_rich_links"),
            schema.hasColumn("rich_links", "title"),
            schema.hasColumn("rich_links", "url"),
            schema.hasColumn("message_rich_links", "global_message_id"),
            schema.hasColumn("message_rich_links", "rich_link")
        else { return [] }
        let dicts = try query(
            """
            SELECT rl.title AS title, rl.url AS url FROM message_rich_links mrl \
            JOIN rich_links rl ON rl.ROWID = mrl.rich_link WHERE mrl.global_message_id = ?
            """,
            [.integer(globalMessageID)]
        )
        return dicts.map { ($0["title"]?.textValue, $0["url"]?.textValue) }
    }

    /// The server_messages state for one message, when a row is stored.
    func serverState(messageRowID: Int64) throws -> MailServerState? {
        guard schema.hasTable("server_messages"),
            schema.hasColumn("server_messages", "message")
        else { return nil }
        func column(_ name: String) -> String {
            schema.hasColumn("server_messages", name) ? name : "NULL AS \(name)"
        }
        let dicts = try query(
            """
            SELECT \(column("junk_level")), \(column("draft")), \(column("forwarded")), \
            \(column("redirected")), \(column("remote_id")) FROM server_messages \
            WHERE message = ? LIMIT 1
            """,
            [.integer(messageRowID)]
        )
        guard let dict = dicts.first else { return nil }
        func flag(_ key: String) -> Bool? { dict[key]?.int64Value.map { $0 != 0 } }
        return MailServerState(
            junkLevel: dict["junk_level"]?.int64Value,
            draft: flag("draft"),
            forwarded: flag("forwarded"),
            redirected: flag("redirected"),
            remoteID: dict["remote_id"]?.textValue ?? dict["remote_id"]?.int64Value.map { "\($0)" }
        )
    }

    /// Calendar events the index extracted for one message.
    func eventRows(messageRowID: Int64) throws -> [MailEventRow] {
        guard schema.hasTable("events"),
            schema.hasColumn("events", "message_id")
        else { return [] }
        func column(_ name: String) -> String {
            schema.hasColumn("events", name) ? name : "NULL AS \(name)"
        }
        let dicts = try query(
            """
            SELECT \(column("start_date")), \(column("end_date")), \(column("location")), \
            \(column("is_all_day")), \(column("ical_uid")), \(column("is_response_requested")) \
            FROM events WHERE message_id = ?
            """,
            [.integer(messageRowID)]
        )
        return dicts.map { dict in
            MailEventRow(
                start: dict["start_date"]?.doubleValue.map { Date(timeIntervalSince1970: $0) },
                end: dict["end_date"]?.doubleValue.map { Date(timeIntervalSince1970: $0) },
                location: dict["location"]?.textValue,
                allDay: dict["is_all_day"]?.int64Value == 1,
                uid: dict["ical_uid"]?.textValue,
                responseRequested: dict["is_response_requested"]?.int64Value == 1
            )
        }
    }

    // MARK: - Businesses, senders, and the schema census

    /// One generic table row as an object: every selected column, plus
    /// `id` from ROWID when the table has no id column of its own (the
    /// engine's `setdefault("id", ...)` in `cmd_businesses`/`cmd_senders`).
    private func tableRowValue(_ dict: [String: MailIndexValue]) -> [String: Value] {
        var object: [String: Value] = [:]
        for (key, value) in dict where key != "__rowid" {
            object[key] = value.toolValue
        }
        if object["id"] == nil, let rowID = dict["__rowid"] {
            object["id"] = rowID.toolValue
        }
        return object
    }

    /// `businesses` rows, optionally filtered by text: the engine searches
    /// address_comment, domain, localized_brand_name, and name (each only
    /// when this store records the column) plus the row identifier as
    /// text. Ported from `cmd_businesses` (engine/commands_intel.py,
    /// Federico Viticci, MIT licensed).
    func businessRows(search: String?, limit: Int, offset: Int) throws -> (items: [Value], count: Int) {
        guard schema.hasTable("businesses") else {
            throw MailIndexQuery.unsupported("the businesses table")
        }
        var bindings: [MailIndexBinding] = []
        var whereClause = ""
        if let search, !search.isEmpty {
            let escaped =
                search
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let needle = "%\(escaped)%"
            var likes: [String] = []
            for column in ["address_comment", "domain", "localized_brand_name", "name"]
            where schema.hasColumn("businesses", column) {
                likes.append("COALESCE(\(column), '') LIKE ? ESCAPE '\\'")
                bindings.append(.text(needle))
            }
            likes.append("CAST(ROWID AS TEXT) LIKE ? ESCAPE '\\'")
            bindings.append(.text(needle))
            whereClause = " WHERE (" + likes.joined(separator: " OR ") + ")"
        }
        let count = try scalarCount("SELECT COUNT(*) AS n FROM businesses\(whereClause)", bindings)
        let dicts = try query(
            "SELECT *, ROWID AS __rowid FROM businesses\(whereClause) ORDER BY ROWID ASC LIMIT ? OFFSET ?",
            bindings + [.integer(Int64(limit)), .integer(Int64(offset))]
        )
        return (dicts.map { .object(tableRowValue($0)) }, count)
    }

    /// `senders` rows, optionally filtered by text: the engine matches
    /// contact_identifier and, through sender_addresses, the sender's
    /// addresses and their comments, keeping each sender once. Rows carry
    /// `bucket` and `userInitiated` under the engine's spellings. Ported
    /// from `cmd_senders` (engine/commands_intel.py, Federico Viticci,
    /// MIT licensed).
    func senderRows(search: String?, limit: Int, offset: Int) throws -> (items: [Value], count: Int) {
        guard schema.hasTable("senders") else {
            throw MailIndexQuery.unsupported("the senders table")
        }
        var clauses: [String] = []
        var bindings: [MailIndexBinding] = []
        var join = ""
        if let search, !search.isEmpty {
            let escaped =
                search
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let needle = "%\(escaped)%"
            if schema.hasColumn("senders", "contact_identifier") {
                clauses.append("COALESCE(senders.contact_identifier, '') LIKE ? ESCAPE '\\'")
                bindings.append(.text(needle))
            }
            if schema.hasTable("sender_addresses"), schema.hasTable("addresses"),
                schema.hasColumn("sender_addresses", "sender"),
                schema.hasColumn("sender_addresses", "address"),
                schema.hasColumn("addresses", "address")
            {
                join =
                    " LEFT JOIN sender_addresses sa ON sa.sender = senders.ROWID"
                    + " LEFT JOIN addresses a ON a.ROWID = sa.address"
                clauses.append("COALESCE(a.address, '') LIKE ? ESCAPE '\\'")
                bindings.append(.text(needle))
                if schema.hasColumn("addresses", "comment") {
                    clauses.append("COALESCE(a.comment, '') LIKE ? ESCAPE '\\'")
                    bindings.append(.text(needle))
                }
            }
        }
        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " OR ")
        let distinct = join.isEmpty ? "" : "DISTINCT "
        let count = try scalarCount(
            "SELECT COUNT(*) AS n FROM (SELECT \(distinct)senders.ROWID AS __rowid FROM senders\(join)\(whereClause))",
            bindings
        )
        let dicts = try query(
            """
            SELECT \(distinct)senders.*, senders.ROWID AS __rowid FROM senders\(join)\(whereClause) \
            ORDER BY senders.ROWID ASC LIMIT ? OFFSET ?
            """,
            bindings + [.integer(Int64(limit)), .integer(Int64(offset))]
        )
        let items: [Value] = dicts.map { dict in
            var object = tableRowValue(dict)
            object["bucket"] = dict["bucket"]?.toolValue ?? .null
            object["userInitiated"] =
                (dict["user_initiated"] ?? dict["userInitiated"])?.toolValue ?? .null
            return .object(object)
        }
        return (items, count)
    }

    /// The generated-summary blob behind one row's reference, when one is stored.
    func summaryBlob(for row: MailIndexMessageRow) throws -> Data? {
        guard let reference = row.generatedSummaryRef,
            schema.hasTable("generated_summaries"),
            schema.hasColumn("generated_summaries", "summary")
        else { return nil }
        let rows = try query(
            "SELECT summary FROM generated_summaries WHERE ROWID = ?",
            [.integer(reference)]
        )
        guard let stored = rows.first?["summary"] else { return nil }
        return stored.blobValue ?? stored.textValue.map { Data($0.utf8) }
    }

    /// The generated-summary blobs behind several rows, keyed by summary row identifier.
    func summaryBlobs(for rows: [MailIndexMessageRow]) throws -> [Int64: Data] {
        let references = Array(Set(rows.compactMap(\.generatedSummaryRef))).sorted()
        guard !references.isEmpty,
            schema.hasTable("generated_summaries"),
            schema.hasColumn("generated_summaries", "summary")
        else { return [:] }
        let marks = references.map { _ in "?" }.joined(separator: ", ")
        let dicts = try query(
            "SELECT ROWID AS id, summary FROM generated_summaries WHERE ROWID IN (\(marks))",
            references.map(MailIndexBinding.integer)
        )
        var blobs: [Int64: Data] = [:]
        for dict in dicts {
            guard let id = dict["id"]?.int64Value, let stored = dict["summary"] else { continue }
            if let blob = stored.blobValue ?? stored.textValue.map({ Data($0.utf8) }) {
                blobs[id] = blob
            }
        }
        return blobs
    }

    /// Store-wide totals, counted the way the engine's stats count them.
    func messageTotals() throws -> MailIndexTotals {
        let hasRead = schema.hasColumn("messages", "read")
        let hasFlagged = schema.hasColumn("messages", "flagged")
        let hasDeleted = schema.hasColumn("messages", "deleted")
        let total = try scalarCount("SELECT COUNT(*) AS n FROM messages")
        var unread: Int?
        if hasRead {
            unread = try scalarCount(
                hasDeleted
                    ? "SELECT COUNT(*) AS n FROM messages WHERE read = 0 AND deleted = 0"
                    : "SELECT COUNT(*) AS n FROM messages WHERE read = 0"
            )
        }
        var flagged: Int?
        if hasFlagged {
            flagged = try scalarCount(
                hasDeleted
                    ? "SELECT COUNT(*) AS n FROM messages WHERE flagged = 1 AND COALESCE(deleted, 0) = 0"
                    : "SELECT COUNT(*) AS n FROM messages WHERE flagged = 1"
            )
        }
        let deleted = hasDeleted ? try scalarCount("SELECT COUNT(*) AS n FROM messages WHERE deleted = 1") : nil
        return MailIndexTotals(total: total, unread: unread, flagged: flagged, deleted: deleted)
    }

    /// Per-mailbox total, live, deleted, and unread buckets from the messages table.
    func mailboxMessageCounts() throws -> [Int64: MailboxMessageCounts] {
        let hasRead = schema.hasColumn("messages", "read")
        let hasDeleted = schema.hasColumn("messages", "deleted")
        let deletedExpr = hasDeleted ? "COALESCE(m.deleted, 0)" : "0"
        let readExpr = hasRead ? "COALESCE(m.read, 0)" : "0"
        let rows = try query(
            """
            SELECT m.mailbox AS mailbox, \(deletedExpr) AS deleted_flag, \(readExpr) AS read_flag, \
            COUNT(*) AS n FROM messages m WHERE m.mailbox IS NOT NULL \
            GROUP BY m.mailbox, deleted_flag, read_flag
            """,
            []
        )
        var buckets: [Int64: (total: Int, live: Int, deleted: Int, unread: Int)] = [:]
        for row in rows {
            guard let mailbox = row["mailbox"]?.int64Value else { continue }
            let n = Int(row["n"]?.int64Value ?? 0)
            let isDeleted = row["deleted_flag"]?.int64Value == 1
            let isUnread = row["read_flag"]?.int64Value == 0
            var bucket = buckets[mailbox] ?? (0, 0, 0, 0)
            bucket.total += n
            if isDeleted {
                bucket.deleted += n
            } else {
                bucket.live += n
                if isUnread {
                    bucket.unread += n
                }
            }
            buckets[mailbox] = bucket
        }
        return buckets.mapValues { bucket in
            MailboxMessageCounts(
                total: bucket.total,
                live: bucket.live,
                deleted: hasDeleted ? bucket.deleted : nil,
                unread: hasRead ? bucket.unread : nil
            )
        }
    }

    /// The counts Mail maintains on the mailboxes table, per mailbox row.
    func mailboxStoredCounts() throws -> [Int64: MailboxStoredCounts] {
        guard schema.hasTable("mailboxes") else { return [:] }
        func column(_ name: String) -> String {
            schema.hasColumn("mailboxes", name) ? name : "NULL AS \(name)"
        }
        let rows = try query(
            """
            SELECT ROWID AS id, \(column("total_count")), \(column("unread_count")), \
            \(column("deleted_count")), \(column("unseen_count")) FROM mailboxes
            """,
            []
        )
        var counts: [Int64: MailboxStoredCounts] = [:]
        for row in rows {
            guard let id = row["id"]?.int64Value else { continue }
            counts[id] = MailboxStoredCounts(
                total: row["total_count"]?.int64Value.map(Int.init),
                unread: row["unread_count"]?.int64Value.map(Int.init),
                deleted: row["deleted_count"]?.int64Value.map(Int.init),
                unseen: row["unseen_count"]?.int64Value.map(Int.init)
            )
        }
        return counts
    }

    /// One index column value as a tool `Value`: integers and reals keep
    /// their type, text stays text, blobs become their base64 text.
    static func value(from stored: MailIndexValue) -> Value {
        switch stored.kind {
        case .null: .null
        case .integer(let number): .int(Int(clamping: number))
        case .double(let number): .double(number)
        case .text(let text): .string(text)
        case .blob(let data): .string(data.base64EncodedString())
        }
    }

    /// The schema census the engine's `schema` command takes
    /// (`SchemaInfo.inspect` with `census=True`): the properties table's
    /// rows, and a row count per table. A table that cannot be counted
    /// names itself in `censusFailures` instead of failing the census.
    func schemaCensus() throws -> MailIndexCensus {
        var properties: [String: MailIndexValue] = [:]
        if schema.hasTable("properties"),
            schema.hasColumn("properties", "key"),
            schema.hasColumn("properties", "value")
        {
            for row in try query("SELECT key, value FROM properties", []) {
                if let key = row["key"]?.textValue {
                    properties[key] = row["value"] ?? MailIndexValue(kind: .null)
                }
            }
        }
        var counts: [String: Int] = [:]
        var failures: [String] = []
        for table in schema.tables.keys.sorted() {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            do {
                counts[table] = try scalarCount("SELECT COUNT(*) AS n FROM \"\(escaped)\"")
            } catch {
                failures.append(table)
            }
        }
        return MailIndexCensus(properties: properties, counts: counts, censusFailures: failures)
    }

    // MARK: - SQLite plumbing

    private static func failure(connection: OpaquePointer) -> MailIndexError {
        let message = String(cString: sqlite3_errmsg(connection))
        let lowered = message.lowercased()
        if lowered.contains("busy") || lowered.contains("locked") {
            return .databaseBusy
        }
        return .queryFailed(message)
    }

    private static func rows(
        connection: OpaquePointer,
        sql: String,
        bindings: [MailIndexBinding]
    ) throws -> [[String: MailIndexValue]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw failure(connection: connection)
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
                throw failure(connection: connection)
            }
        }
        var results: [[String: MailIndexValue]] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            var row: [String: MailIndexValue] = [:]
            let columnCount = sqlite3_column_count(statement)
            for column in 0 ..< columnCount {
                guard let name = sqlite3_column_name(statement, column) else { continue }
                row[String(cString: name)] = value(statement: statement, column: column)
            }
            results.append(row)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            throw failure(connection: connection)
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

let mailIndexSQLiteTransient = SQLiteHelpers.transient
