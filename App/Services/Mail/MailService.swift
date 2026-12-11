import AppKit
import CryptoKit
import Darwin
import Foundation
import SQLite3
import UniformTypeIdentifiers
import Envelope
import JSONSchema
import OSLog
import OrderedCollections

// Parts of this file are ported from MailCTL by Federico Viticci (MIT licensed):
// the mailbox-role heuristic table (engine/accounts.py), the body URL
// extraction (engine/emlx.py), the plist decoders (engine/plists.py), the
// Remind Me join (engine/intelligence.py), and the List-Unsubscribe parsing
// (engine/unsubscribe.py). Tier B adds ports of the category decoration
// (engine/categories.py), the flag/flag-color decoders (engine/rows.py),
// the summary and follow-up decoding (engine/intelligence.py), and the
// .emlx locator (engine/locator.py). The read-parity slice adds ports of
// the search query grammar (engine/query.py, engine/dates.py), the
// Accounts4.sqlite account records and mailbox roles (engine/accounts.py),
// and the body/headers/links text extraction (engine/emlx.py). The
// run-command reads add ports of the businesses and senders table reads
// (engine/commands_intel.py), the VIP and flag-mailbox plist decoders
// (engine/plists.py), the calendar payload and VEVENT parsing
// (engine/emlx.py), and the schema census (engine/schema.py). Each port
// says so again where it lands.

private let log = Logger.service("mail")
private let defaultMailDirectoryURL = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Mail")
let mailDirectoryBookmarkKey = "me.mattt.iMCP.mailDirectoryBookmark"
private let defaultLimit = 30
let mailMaximumLimit = 100
private let maximumLimit = mailMaximumLimit
/// The largest page a caller may ask for. Envelope pages at 100; larger
/// requests walk those pages, as the engine's 500-row lists do.
private let maximumToolLimit = 500
/// The largest offset a caller may skip, as the engine's list schema allows.
private let maximumOffset = 100_000

final class MailService: NSObject, Service, NSOpenSavePanelDelegate, Sendable {
    static let shared = MailService()

    /// The Mail folder to read when no folder is bookmarked.
    private let mailDirectoryURL: URL

    /// The store for the most recently resolved Mail folder URL.
    /// A store runs one operation at a time, so concurrent reads wait their turn.
    private let currentStore = OSAllocatedUnfairLock<Envelope.Store?>(initialState: nil)

    /// Runs the AppleScript that changes Mail (Tier D writes) through Mail.app.
    /// Tests substitute a fake that sends nothing to Mail.
    let scriptRunner: any MailScriptRunning

    /// The draft request-id records (Tier D dedupe), in iMCP's Application Support folder.
    let draftRequestStore: MailDraftRequestStore

    /// The draft templates kept by iMCP, in its Application Support folder.
    let templateStore: MailTemplateStore

    /// Where inline attachment bytes are staged for Mail to attach, in iMCP's
    /// Application Support folder. Mail reads the staged files by path.
    let stagingDirectory: URL

    /// The Mail folder grant: the stored bookmark and whether it allows writes.
    /// New grants are read-write (`activate` and Settings); a bookmark stored
    /// before read-write grants existed stays read-only until the person grants
    /// the folder again, and keeps working for reads meanwhile.
    let directoryGrant: MailDirectoryGrant

    /// The read-only grant of `~/Library/Accounts`, behind the Accounts4
    /// account records (names, types, special-mailbox roles). It is a
    /// separate bookmark from the Mail folder grant, which never covers
    /// `~/Library/Accounts`; without it those reads refuse precisely and
    /// the Envelope-derived answers stand.
    let accountsGrant: MailAccountsGrant

    /// Creates a service for a Mail folder.
    /// - Parameter mailDirectoryURL: The Mail folder to read when no folder is bookmarked.
    ///   The default is `~/Library/Mail`.
    /// - Parameter scriptRunner: The Mail scripting runner for Tier D writes.
    ///   The live runner drives Mail.app; tests pass a fake.
    /// - Parameter directoryGrant: The Mail folder bookmark store. Tests inject
    ///   one over a temporary folder and throwaway defaults, as the Notes
    ///   Downloads grant tests inject theirs.
    /// - Parameter accountsGrant: The Accounts folder grant; tests pass one
    ///   over a temporary folder and defaults.
    init(
        mailDirectoryURL: URL? = nil,
        scriptRunner: any MailScriptRunning = AppleMailScriptRunner(),
        directoryGrant: MailDirectoryGrant? = nil,
        accountsGrant: MailAccountsGrant = MailAccountsGrant()
    ) {
        let root = mailDirectoryURL ?? defaultMailDirectoryURL
        self.mailDirectoryURL = root
        self.scriptRunner = scriptRunner
        self.directoryGrant =
            directoryGrant ?? MailDirectoryGrant(defaults: .standard, expectedFolder: root)
        self.draftRequestStore = MailDraftRequestStore()
        self.templateStore = MailTemplateStore()
        self.stagingDirectory = MailWritePaths.stagingDirectory
        self.accountsGrant = accountsGrant
    }

    var isActivated: Bool {
        get async {
            let isActivated = canAccessDatabase
            log.debug("Mail service activation status: \(isActivated)")
            return isActivated
        }
    }

    /// Asks for the Mail folder when the index is not readable yet.
    ///
    /// Activation reports failures in an alert and never throws.
    /// `mail_compose` needs no folder access,
    /// so a canceled or denied grant must leave the service on.
    func activate() async throws {
        guard !Task.isCancelled else { return }
        if canAccessDatabase {
            log.debug("Using the Mail index with the current grant")
            return
        }

        log.debug("Opening folder picker for the Mail folder")
        guard let selectedURL = await showFolderPicker() else { return }
        guard !Task.isCancelled else { return }

        do {
            try await withSecurityScopedAccess(selectedURL) { url in
                try await store(for: url).checkAccess()
                try Task.checkCancellation()
                try storeBookmark(for: url)
            }
            log.debug("Granted access to the Mail folder")
        } catch is CancellationError {
            return
        } catch {
            log.error("Mail folder access failed: \(error.localizedDescription)")
            await showAlert(
                title: "Mail reading is unavailable",
                message: MailToolError(underlying: error).localizedDescription + " Composition is still available."
            )
        }
    }

    /// The native write tools are the only writes now that the engine is gone, and they
    /// start on, as `mail_compose` did before the engine's write tools arrived.
    var writesEnabledByDefault: Bool { true }

    var tools: [Tool] {
        // Final step (engines#10): no Mail engine tools are appended any more.
        // `return` turns off the protocol's result builder.
        return builtInTools
    }

    @ToolBuilder private var builtInTools: [Tool] {
        Tool(
            name: "mail_mailboxes_list",
            description:
                "List mailboxes in the local Mail index. Use each @id as the mailbox search filter. Account email is included when available. Each mailbox carries counts (total, unread, deleted, unseen) exactly as Mail maintains them on the index's mailboxes table — never recomputed from message rows, so deleted messages and label-only membership are already inside the stored numbers; a count the index does not record is null. account keeps only one account's mailboxes, resolved as the engine resolves it: exact or partial account UUID (@id), name, or email/address, preferring the Accounts grant's records when granted and otherwise the Envelope-derived @id and email (an ambiguous partial then refuses; an unknown account refuses). tree nests mailboxes under their parents by path segment (synthetic parents carry mailbox null), adds each mailbox's Info.plist record when Mail left one, and takes the display name from its MailboxName as the engine does. Roles are guessed from mailbox names, then corrected by the account's special-mailbox settings when the Accounts grant is on; roleSource says which (\"accounts\" or \"heuristic\"). Without the Accounts grant the account records in ~/Library/Accounts are not read and that is named under unavailable. Deltas from the engine's mail_mailboxes, honestly: ids are native (@id is store:row, and id carries the bare row the engine calls id; account is an {@id,email} object where the engine's account is the UUID string, also given as accountID); flat rows are in mailbox row order and tree nodes sort by account then path, as the engine's outputs do; the flat envelope is the native item list with a count, not the engine's mailboxes key and meta; a null stored count is null here where the engine reports 0; a file-URL (On My Mac) mailbox's account, path and name are derived from its store folder (the account folder under the version directory, the remaining folders with .mbox stripped) where the engine's URL parse reports an empty account, the full filesystem path and the .mbox name and finds no Info.plist or role for it. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description:
                            "Only this account: its UUID (@id), name, or email/address from mail_accounts_list, whole or partial. Names and alias addresses need the Accounts grant; without it only @id and email resolve."
                    ),
                    "tree": .boolean(
                        description:
                            "Nest mailboxes under their parents by path, with each mailbox's Info.plist record when present"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mailboxes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.mailboxesList(in: arguments)
        }

        Tool(
            name: "mail_status",
            description:
                "Report how native Mail reading stands, without reading any message: whether the Mail index is readable, the store name, the mailbox count when the index reads, the stored folder grant's access level (read-only), the macOS Full Disk Access and Mail Automation states read without prompting, and which native features (mailbox list, search views, Boolean query search with bounded body scan, inbox categories, drafts, message read/show/info, headers, body, links, attachment list, accounts and the Accounts4 records behind their grant, stats, rules, rule toggle, signatures, smart mailboxes, Remind Me, unsubscribe info, compose, writes) are available, with a reason for each that is not. This is iMCP+'s own answer to the engine's doctor, capabilities and permissions-status tools, which it replaces; it never raises the Automation prompt or opens Full Disk Access settings. Native Mail writes run through Apple Mail scripting under Mail's \"Allow tools that make changes\" setting and the macOS Automation permission. Flagged, threads, attachment fetch, urgent, follow-up, categories and generated summaries are read directly from the index tables when this store's schema records them, and say so when it does not. High-impact and send-later lists, one mailbox's messages, calendar events, the business and sender tables, and the store schema census are read directly too. There is deliberately no body search index to build, update or drop: body search runs on demand (bounded scans), and the report's bodyIndex feature says so.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Status",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            MailDraftWrites.purgeStaleStaging(self.stagingDirectory)
            var storeName: String?
            var indexPresent = false
            do {
                let (root, isStale) = try self.resolveBookmarkURL() ?? (self.mailDirectoryURL, false)
                let location = try self.withSecurityScopedAccess(root) { root in
                    if isStale {
                        self.directoryGrant.renewIfStale(root, isStale: isStale)
                    }
                    return try self.store(for: root).location()
                }
                indexPresent = FileManager.default.fileExists(atPath: location.indexURL.path)
                storeName = location.versionURL.lastPathComponent
            } catch {
                log.debug("Mail status could not locate the store: \(error.localizedDescription)")
            }
            let readable = self.canAccessDatabase
            var mailboxCount: Int?
            var indexFeatures: MailIndexFeatures?
            if readable {
                mailboxCount = try? await self.withStore { store in try await store.mailboxes().count }
                indexFeatures = try? self.withMailIndex { reader, _ -> MailIndexFeatures in reader.features() }
            }
            // Read without prompting: no Automation alert, no launching Mail.
            let permissions = MailPermissions(
                fullDiskAccess: MailSystemPermissions.fullDiskAccess(),
                automation: await MailSystemPermissions.automationMail()
            )
            let accessLevel =
                self.directoryGrant.accessLevel == .readWrite ? "read-write" : "read"
            return MailStatus.report(
                readable: readable,
                indexPresent: indexPresent,
                storeName: storeName,
                mailboxCount: mailboxCount,
                indexFeatures: indexFeatures,
                permissions: permissions,
                accessLevel: accessLevel,
                accountsGrantAvailable: self.accountsGrant.hasGrant
            )
        }

        Tool(
            name: "mail_accounts_list",
            description:
                "List Mail accounts. With the read-only Accounts grant (Settings > Mail > Accounts folder), each account carries its Accounts4.sqlite record as the engine reports it: id, name, type, addresses, specialMailboxes (the role-to-name settings Mail keeps), roleSource, gmailLabelStores, diskRoot, and parent when the account is a child of another, beside the native @id, email, mailboxCount and mailboxes. Without that grant — ~/Library/Accounts is outside the Mail folder grant — only the Envelope-derived answer stands (each account's @id, email and mailbox count) and the missing records are named under unavailable; nothing is guessed. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Accounts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            try await self.accountsList()
        }

        Tool(
            name: "mail_store_stats",
            description:
                "Counts the index can answer exactly: indexed messages in the whole store and per mailbox, mailbox and account counts, each mailbox's guessed role, and — read directly from the index tables — total, unread, flagged and deleted message counts overall and unread/deleted per mailbox, as the engine's mail_stats totals them. A count whose column this store's index lacks is null and named under unavailable, never estimated. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Store Stats",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }
            let accountIDs = Set(mailboxes.compactMap { $0.account?.id })
            let indexCounts: (totals: MailIndexTotals, perMailbox: [Int64: MailboxMessageCounts])? =
                try? self.withMailIndex {
                    reader,
                    _ -> (totals: MailIndexTotals, perMailbox: [Int64: MailboxMessageCounts]) in
                    (totals: try reader.messageTotals(), perMailbox: try reader.mailboxMessageCounts())
                }
            return MailStoreStats.value(
                indexedMessageCount: indexCounts?.totals.total,
                mailboxes: mailboxes.map { mailbox in
                    let counts = indexCounts?.perMailbox[mailbox.id.rowID]
                    return MailStoreStats.MailboxRow(
                        id: mailbox.id.description,
                        name: mailbox.name,
                        role: mailbox.role,
                        indexedMessageCount: indexCounts != nil ? (counts?.total ?? 0) : nil,
                        unreadCount: counts?.unread,
                        deletedCount: counts?.deleted
                    )
                },
                accountCount: accountIDs.count,
                totals: indexCounts?.totals
            )
        }

        Tool(
            name: "mail_rules_list",
            description:
                "List Mail's rules from its SyncedRules, UnsyncedRules and RulesActiveState property lists in the scoped Mail folder: id, name, whether synced, whether active (from the active-state list, else the rule's Enabled value), and the criteria and actions as Mail stores them, decoded but not interpreted. This is iMCP+'s own answer to the engine's mail_rules tool, which it replaces; the name carries _list because mail_rules is the engine name. Rule criteria and actions are returned as stored; nothing is evaluated. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Rules",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            let rules = try self.withMailData { mailData in
                MailPlists.rules(
                    synced: self.readPlist(at: mailData.appendingPathComponent(MailPlists.syncedRulesName)),
                    unsynced: self.readPlist(at: mailData.appendingPathComponent(MailPlists.unsyncedRulesName)),
                    active: self.readPlist(at: mailData.appendingPathComponent(MailPlists.rulesActiveStateName))
                )
            }
            log.debug("Successfully listed \(rules.count) mail rules")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(rules),
                "count": .int(rules.count),
            ]
        }

        Tool(
            name: "mail_signatures_list",
            description:
                "List Mail's signatures from AllSignatures.plist and the .mailsignature files in the Signatures folder of the scoped Mail folder: id, name, and the accounts each belongs to when AllSignatures records them. includeBody (also spelled body, as the engine's mail_signatures spells it) adds each signature's text. A signature only in a file is listed by its file stem. This is iMCP+'s own answer to the engine's mail_signatures tool, which it replaces; the name carries _list because mail_signatures is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "includeBody": .boolean(
                        description: "Include each signature's text"
                    ),
                    "body": .boolean(
                        description: "The engine's spelling of includeBody"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Signatures",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let includeBody =
                try self.argument("includeBody", in: arguments, as: \.boolValue)
                ?? self.argument("body", in: arguments, as: \.boolValue) ?? false
            let signatures = try self.withMailData { mailData in
                let signaturesURL = mailData.appendingPathComponent("Signatures")
                var files: [(String, String)] = []
                if let names = try? FileManager.default.contentsOfDirectory(atPath: signaturesURL.path) {
                    for name in names.sorted() where name.hasSuffix(".mailsignature") {
                        let url = signaturesURL.appendingPathComponent(name)
                        if let data = try? Data(contentsOf: url) {
                            files.append((name, String(decoding: data, as: UTF8.self)))
                        }
                    }
                }
                return MailPlists.signatures(
                    allSignatures: self.readPlist(
                        at: signaturesURL.appendingPathComponent(MailPlists.allSignaturesName)
                    ),
                    files: files,
                    includeBody: includeBody
                )
            }
            log.debug("Successfully listed \(signatures.count) signatures")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(signatures),
                "count": .int(signatures.count),
            ]
        }

        Tool(
            name: "mail_smart_mailboxes_list",
            description:
                "List smart mailbox definitions from SyncedSmartMailboxes.plist and SmartMailboxesLocalProperties.plist in the scoped Mail folder: id, name, whether all criteria must be satisfied, and the criteria as Mail stores them, decoded but not evaluated. Local properties are attached when the local list names the same id. This is iMCP+'s own answer to the engine's mail_smart_mailboxes tool, which it replaces; the name carries _list because mail_smart_mailboxes is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Smart Mailboxes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            let mailboxes = try self.withMailData { mailData in
                MailPlists.smartMailboxes(
                    synced: self.readPlist(
                        at: mailData.appendingPathComponent(MailPlists.syncedSmartMailboxesName)
                    ),
                    local: self.readPlist(
                        at: mailData.appendingPathComponent(MailPlists.smartMailboxesLocalName)
                    )
                )
            }
            log.debug("Successfully listed \(mailboxes.count) smart mailboxes")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(mailboxes),
                "count": .int(mailboxes.count),
            ]
        }

        Tool(
            name: "mail_remind_me_list",
            description:
                "List Remind Me items from the remindMe property list in the scoped Mail folder, joined to index messages by their message_id hash when the index names one: each item has its reminder date, display date, the Message-ID Mail recorded, and the joined message when one is found. The join scans up to 5000 newest messages (join.scanned and join.exhaustive say how far it got), because Envelope cannot look a message up by message_id. Items Mail keeps only in the index's read_later_date column are unioned in after the joined items (source read_later_date, counted under join.readLater) when this store records that column; a store without it keeps the plist-only answer and says so under unavailable. account, mailbox, unread and since keep only joined items that match, as the engine keeps only joined items under those filters; all_mailboxes is accepted and changes nothing, because Remind Me items are already cross-mailbox. sort accepts received only; sent and display are refused because Envelope exposes no sent or display date. fields accepts minimal, standard and full for the joined message. This is iMCP+'s own answer to the engine's mail_remind_me tool, which it replaces; the name carries _list because mail_remind_me is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description:
                            "Only items joined to a message in this account: its @id or email from mail_accounts_list. Account names are not in the Envelope index."
                    ),
                    "mailbox": .string(
                        description:
                            "Only items joined to a message in matching mailboxes: an @id from mail_mailboxes_list, a role (inbox, drafts, sent, junk, trash, archive, all-mail, outbox, send-later), a name, or a url substring."
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; Remind Me items are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; Remind Me items are already cross-mailbox"
                    ),
                    "unread": .boolean(
                        description: "Only items joined to an unread message"
                    ),
                    "since": .string(
                        description:
                            "Only items joined to a message received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum items to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching items (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default). sent and display are refused: Envelope has no sent or display date.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Detail of the joined message: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Remind Me",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let options = try self.listOptions(in: arguments, defaultLimit: 50)
            if options.threads {
                throw MailError.invalidArgument(
                    "threads is refused for Remind Me: each Remind Me item is one message, so there is no conversation to group by"
                )
            }
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }
            let scope = try MailSearchScope.resolve(
                account: options.account,
                mailbox: options.mailbox,
                mailboxes: mailboxes.map {
                    MailSearchScope.Row(
                        idDescription: $0.id.description,
                        rowID: $0.id.rowID,
                        name: $0.name,
                        url: $0.url,
                        role: $0.role,
                        accountID: $0.account?.id,
                        accountEmail: $0.account?.email
                    )
                }
            )
            let plist = try self.withMailData { mailData in
                self.readPlist(at: mailData.appendingPathComponent(MailPlists.remindMeName))
            }
            let entries = MailRemindMe.entries(fromPlist: plist)
            let wantedHashes = Set(entries.map(\.hashKey))
            let matchedRows: [MailRemindMe.MessageRow]
            var readLaterItems: [Value] = []
            var readLaterUnavailable: String?
            let directLookup = try self.withMailIndex {
                reader,
                _ -> (
                    matched: [MailRemindMe.MessageRow],
                    laterRows: [MailIndexMessageRow]?,
                    laterTruncated: Bool,
                    laterError: String?
                ) in
                let rows = try reader.rows(forMessageIDHashes: wantedHashes)
                let mapped = rows.map { row in
                    MailRemindMe.MessageRow(
                        id: row.idText,
                        mailboxRowID: row.mailboxRowID ?? 0,
                        subject: row.subject,
                        sender: row.senderAddress,
                        date: row.dateReceived ?? .distantPast,
                        isRead: row.isRead ?? false,
                        messageID: row.messageIDHash,
                        mailboxURL: row.mailboxURL
                    )
                }
                do {
                    let (laterRows, readLaterTruncated) = try reader.readLaterRows(
                        scope: MailIndexScope(
                            mailboxRowIDs: scope.mailboxRowIDs.map { $0.sorted() },
                            unreadOnly: options.unreadOnly,
                            since: options.since,
                            excludeDeleted: true
                        )
                    )
                    return (mapped, laterRows, readLaterTruncated, nil)
                } catch {
                    return (
                        mapped,
                        nil,
                        false,
                        "message_global_data.read_later_date could not be read from this store's index (\(error.localizedDescription)), so items Mail keeps only there are not listed."
                    )
                }
            }
            matchedRows = directLookup.matched
            let joined = MailRemindMe.join(
                entries: entries,
                messages: matchedRows,
                fields: options.fields,
                mailboxRowIDs: scope.mailboxRowIDs,
                unreadOnly: options.unreadOnly,
                since: options.since
            )
            if let laterRows = directLookup.laterRows {
                let joinedIDs = Set(joined.items.compactMap { $0.objectValue?["id"]?.stringValue })
                readLaterItems =
                    laterRows
                    .filter { !joinedIDs.contains($0.idText) }
                    .map { row in
                        [
                            "messageIdHash": row.messageIDHash.map(Value.string) ?? .null,
                            "date": row.readLaterDate.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                            "displayDate": row.readLaterDate.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                            "messageId": .null,
                            "id": .string(row.idText),
                            "source": .string("read_later_date"),
                            "message": row.value(forFields: options.fields),
                        ] as [String: Value]
                    }
                    .map(Value.object)
                if directLookup.laterTruncated {
                    readLaterUnavailable =
                        "message_global_data.read_later_date has over \(MailIndexReader.maximumReadLaterRows) rows in this scope, so only the first \(MailIndexReader.maximumReadLaterRows) are listed here."
                }
            } else {
                readLaterUnavailable = directLookup.laterError
            }
            var allItems = joined.items
            allItems.insert(contentsOf: readLaterItems, at: joined.joinedCount)
            let page = Array(allItems.dropFirst(options.offset).prefix(options.limit))
            log.debug("Listed \(page.count) Remind Me items (\(joined.joinedCount) joined)")
            var result: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(page),
                "count": .int(allItems.count),
                "offset": .int(options.offset),
                "limit": .int(options.limit),
                "join": [
                    "joined": .int(joined.joinedCount),
                    "unmatched": .int(joined.items.count - joined.joinedCount),
                    "readLater": .int(readLaterItems.count),
                    "scanned": .int(matchedRows.count),
                    "exhaustive": .bool(true),
                    "description": .string(
                        "Messages were matched directly in the Envelope Index by message_id."
                    ),
                ],
            ]
            if let readLaterUnavailable {
                result["unavailable"] = ["readLaterDate": .string(readLaterUnavailable)]
            }
            return Value.object(result)
        }

        Tool(
            name: "mail_messages_search",
            description:
                "Search local sender and subject metadata. Filters combine with AND; newest first by received date. To get the next page, pass nextCursor as cursor with the same filters. Does not search bodies or download messages. Sync status is unknown; empty results do not prove the server mailbox is empty. view picks a named list: recent (every mailbox, the default), unread, inbox (mailboxes guessed to be the inbox), or drafts (mailboxes guessed to be drafts). The inbox and drafts guesses use the mailbox name, so a custom-named inbox or drafts mailbox is missed; those views scan to fill the page and report no scope count. The engine's recent and unread list arguments are accepted here: account (an @id or email from mail_accounts_list; account names are not in the Envelope index), mailbox (an @id, a role, a name, or a url substring, resolved over mail_mailboxes_list), all_mailboxes (with inbox or drafts, searches every mailbox instead of the guessed role; recent and unread are already cross-mailbox), unread, since (received at or after YYYY-MM-DD local time or an ISO 8601 date), offset (skips matching rows by walking cursor pages), limit up to 500, and fields (minimal drops the mailbox field; standard is the usual row; full adds messageID and mailboxURL). sort accepts received only on the Envelope path: sent and display are refused there because Envelope exposes only the received date, and threads=true is refused there (use mail_thread, or threads=true on mail_messages_flagged, mail_messages_urgent, and mail_messages_follow_up, which read conversation_id directly). With query, the search reads the index directly like those lists: sort may be received, sent or display (refused when the index lacks that date), threads groups by conversation, and the engine's Boolean query language applies over index columns; body=true scans up to 500 candidates' text for the query's words beside the filters. When mailbox or account matches several mailboxes, the search filters on each message's home mailbox; label-only membership in a matched mailbox is not matched in that case. Rows tie-break by row identifier descending; the engine ties-break ascending.",
            inputSchema: .object(
                properties: [
                    "view": .string(
                        description:
                            "Named list: recent (default), unread, inbox, or drafts. unread refuses an isRead of true; inbox and drafts match mailboxes by their guessed role",
                        enum: ["recent", "unread", "inbox", "drafts"]
                    ),
                    "query": .string(
                        description:
                            "Boolean search query over index columns: from: to: cc: subject: category: subcategory: mailbox: in: label: account: is: has: filename: larger: smaller: before: after: on: newer-than: older-than:, with - to exclude and \"quoted phrases\". Words match subjects. Unknown tokens are refused as invalid_query. When query is given, the search reads the index directly, so threads, sent/display sort and fields full are answered from index columns; sender, subject, start, end, isRead and cursor are refused beside it (use offset)."
                    ),
                    "body": .boolean(
                        description:
                            "With query: look for its words in message text instead of subjects, reading at most 500 candidates in sort order (bodySearch in the result says how far the scan got). Filters in the query still narrow candidates first."
                    ),
                    "sender": .string(
                        description: "Sender address substring"
                    ),
                    "subject": .string(
                        description: "Subject substring"
                    ),
                    "account": .string(
                        description:
                            "Only this account: its @id or email address from mail_accounts_list. Account names are not in the Envelope index."
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list such as \"V10:12\", a role (inbox, drafts, sent, junk, trash, archive, all-mail, outbox, send-later), a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description:
                            "With view inbox or drafts, search every mailbox instead of the guessed role. Recent and unread already search every mailbox."
                    ),
                    "allMailboxes": .boolean(
                        description:
                            "With view inbox or drafts, search every mailbox instead of the guessed role. Recent and unread already search every mailbox."
                    ),
                    "unread": .boolean(
                        description: "Only unread messages. Refuses an isRead of true."
                    ),
                    "threads": .boolean(
                        description:
                            "Group by conversation, paging by conversation. Refused without query (Envelope exposes no conversation_id to group by; use mail_thread, or threads on the flagged/urgent/follow-up lists). With query the index grouping is used and counts matching conversations."
                    ),
                    "since": .string(
                        description:
                            "Received at or after this day (YYYY-MM-DD, local midnight) or ISO 8601 date. Combines with start by taking the later bound."
                    ),
                    "start": .string(
                        description:
                            "Start of the date range (inclusive). If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End of the date range (exclusive). If timezone is omitted, local time is assumed. A date-only value includes that whole local day.",
                        format: .dateTime
                    ),
                    "isRead": .boolean(
                        description: "If true, fetch read messages; if false, unread; if omitted, fetch all"
                    ),
                    "limit": .integer(
                        description: "Maximum messages to return (1 to 500)",
                        default: .int(defaultLimit),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description:
                            "Skip the first N matching messages (0 to 100000), counting from cursor when one is given",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default). sent and display are refused: the Envelope index exposes only the received date.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description:
                            "Row detail: minimal (id, date, sender, subject, read state), standard (default), or full (adds messageID and mailboxURL). Flagged and conversation fields are not in the Envelope index at any width.",
                        enum: ["minimal", "standard", "full"]
                    ),
                    "cursor": .string(
                        description: "The nextCursor value from a previous search with the same filters"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            log.debug("Starting mail search with arguments: \(arguments)")

            // A Boolean query reads the Envelope Index directly (columns
            // Envelope does not expose included), like the Tier B lists.
            if let query = try self.argument("query", in: arguments, as: \.stringValue),
                !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return try await self.querySearch(query: query, in: arguments)
            }

            var request = Envelope.Message.FetchRequest()
            request.sender = try self.argument("sender", in: arguments, as: \.stringValue)
            request.subject = try self.argument("subject", in: arguments, as: \.stringValue)
            if let start = try self.argument("start", in: arguments, as: \.stringValue) {
                guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: start) else {
                    throw MailError.invalidArgument("start must be an ISO 8601 date")
                }
                request.startDate = Calendar.current.normalizedStartDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            }
            if let end = try self.argument("end", in: arguments, as: \.stringValue) {
                guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: end) else {
                    throw MailError.invalidArgument("end must be an ISO 8601 date")
                }
                request.endDate = Calendar.current.normalizedEndDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            }
            request.isRead = try self.argument("isRead", in: arguments, as: \.boolValue)
            request.limit = try self.argument("limit", in: arguments, as: \.intValue) ?? defaultLimit
            if let cursor = try self.argument("cursor", in: arguments, as: \.stringValue) {
                guard let parsed = Envelope.Message.FetchRequest.Cursor(cursor) else {
                    throw MailError.invalidArgument("cursor must be a nextCursor value from mail_messages_search")
                }
                request.cursor = parsed
            }

            let options = try self.listOptions(in: arguments, defaultLimit: defaultLimit)
            if options.threads {
                throw MailError.invalidArgument(
                    "threads is refused on mail_messages_search: Envelope exposes no conversation_id to group by. Use mail_thread for one conversation, or threads=true on mail_messages_flagged, mail_messages_urgent, or mail_messages_follow_up. Omit threads or pass false."
                )
            }
            if let since = options.since {
                request.startDate = [request.startDate, since].compactMap { $0 }.max()
            }
            if options.unreadOnly {
                if request.isRead == true {
                    throw MailError.invalidArgument("unread cannot be combined with isRead true")
                }
                request.isRead = false
            }

            let view = try self.mailView(in: arguments)
            if view == .unread {
                if request.isRead == true {
                    throw MailError.invalidArgument("view unread cannot be combined with isRead true")
                }
                request.isRead = false
            }
            // With all_mailboxes the role filter is dropped, as the engine's
            // inbox search widens instead of naming a role.
            let role = options.allMailboxes ? nil : view.role
            guard (1 ... maximumToolLimit).contains(options.limit) else {
                throw MailError.invalidArgument("limit must be 1 through 500")
            }
            request.limit = options.limit

            // Resolve account and mailbox names over the mailbox list. A bare
            // @id keeps the fast path: Envelope itself refuses one that is
            // not in the index.
            var mailboxRowIDs: Set<Int64>?
            if options.account != nil || options.mailbox != nil {
                let mailboxes = try await self.withStore { store in try await store.mailboxes() }
                let resolution = try MailSearchScope.resolve(
                    account: options.account,
                    mailbox: options.mailbox,
                    mailboxes: mailboxes.map {
                        MailSearchScope.Row(
                            idDescription: $0.id.description,
                            rowID: $0.id.rowID,
                            name: $0.name,
                            url: $0.url,
                            role: $0.role,
                            accountID: $0.account?.id,
                            accountEmail: $0.account?.email
                        )
                    }
                )
                mailboxRowIDs = resolution.mailboxRowIDs
                if let single = resolution.singleMailboxID {
                    request.mailboxID = single
                }
            } else if let mailbox = arguments["mailbox"], !mailbox.isNull {
                request.mailboxID = try self.mailboxID(from: mailbox)
            }

            let needsScan =
                role != nil
                || options.offset > 0
                || options.limit > maximumLimit
                || (mailboxRowIDs.map { $0.count > 1 } ?? false)
            if needsScan {
                return try await self.scopedSearch(
                    request,
                    role: role,
                    mailboxRowIDs: mailboxRowIDs,
                    offset: options.offset,
                    limit: options.limit,
                    fields: options.fields
                )
            }
            let fetchRequest = request
            let fields = options.fields
            return try await self.withStore { store in
                let result = try await store.search(fetchRequest)
                return Envelope.Store.SearchResult.pageValue(
                    records: result.records,
                    nextCursor: result.nextCursor,
                    indexedMessageCount: result.indexedMessageCount,
                    fields: fields
                )
            }
        }

        Tool(
            name: "mail_messages_read",
            description:
                "Read local MIME content by a returned message identifier: a mail_messages_search @id, a bare row number, mid:<Message-ID>, or gid:<global_message_id> (a mid: or gid: naming several rows describes the lowest and says so under matches). HTML is returned as labeled data; remote content is never loaded. Attachments are listed without their content; isStoredSeparately marks parts that Mail keeps outside the message file. maxChars cuts the text after that many characters and adds truncated.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "Message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
                    ),
                    "maxChars": .integer(
                        description: "Cut the text after this many characters (1 to 200000)",
                        minimum: 1,
                        maximum: 200_000
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let resolved = try await self.resolvedMessage(in: arguments)
            let identifier = resolved.identifier
            let maxChars = try self.maxChars(in: arguments)

            // The store closes its database connection before it reads the message file.
            let content = try await self.content(of: identifier)
            return self.addingMatches(
                content.value(for: identifier, maxChars: maxChars),
                matches: resolved.matches
            )
        }

        Tool(
            name: "mail_messages_headers",
            description:
                "The decoded headers of one message, in source order, duplicates kept. Values have RFC 2047 encoded words decoded and folded lines joined. raw returns the header block exactly as received (folding kept, no decoding) from the message file. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:, as mail_messages_read does. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    ),
                    "raw": .boolean(
                        description: "Return the raw header block as text instead of decoded headers"
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Mail Headers",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let resolved = try await self.resolvedMessage(in: arguments)
            let identifier = resolved.identifier
            if try self.argument("raw", in: arguments, as: \.boolValue) ?? false {
                let data = try await self.emlxData(of: identifier)
                guard let raw = MailMimeParts.rawHeaderBlock(in: data) else {
                    throw MailError.invalidArgument("message \(identifier.description) has no readable header block")
                }
                return self.addingMatches(
                    [
                        "@id": .string(identifier.description),
                        "raw": .string(raw),
                    ],
                    matches: resolved.matches
                )
            }
            let content = try await self.content(of: identifier)
            return self.addingMatches(
                [
                    "@id": .string(identifier.description),
                    "headers": .array(content.headers.map { ["name": .string($0.name), "value": .string($0.value)] }),
                ],
                matches: resolved.matches
            )
        }

        Tool(
            name: "mail_messages_body",
            description:
                "The decoded body of one message. By default the plain-text body when Mail has one (a blank plain part beside an HTML part falls back to the HTML text), else the HTML source; html returns the HTML source instead when Mail kept one. maxChars (also max_chars) cuts text after that many characters, default 20000. part returns one MIME part by the partId mail_messages_attachments lists: a downloaded text part as text, other downloaded bytes as base64; a part Mail has not fetched is partial, never empty bytes. raw returns the whole message as received: rfc822 is the RFC 822 bytes (the engine's field) and emlx the whole .emlx file, both base64, up to 4 MiB as stored (larger is partial with bodyAvailability too_large), and raw wins over part and html. A message whose file cannot be read is partial with bodyAvailability not_downloaded. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:, as mail_messages_read does. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    ),
                    "html": .boolean(
                        description: "Return the HTML source instead of plain text when Mail kept an HTML part"
                    ),
                    "raw": .boolean(
                        description: "Return the whole message as received, base64 (rfc822 and the whole .emlx file)"
                    ),
                    "part": .string(
                        description: "One MIME part, by the partId mail_messages_attachments lists"
                    ),
                    "maxChars": .integer(
                        description: "Cut the text after this many characters (1 to 200000, default 20000)",
                        minimum: 1,
                        maximum: 200_000
                    ),
                    "max_chars": .integer(
                        description: "The engine's spelling of maxChars",
                        minimum: 1,
                        maximum: 200_000
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Mail Body",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.messageBody(in: arguments)
        }

        Tool(
            name: "mail_messages_links",
            description:
                "Mail's rich links for one message first (source rich_links, title and url, from the index), then the HTML part's link targets (source html), then web addresses found in the decoded body text (source body), duplicates by url removed keeping the first source, at most 100 body-derived links. When this store's index has no rich-link tables that is named under unavailable and the other sources still answer. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:, as mail_messages_read does. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    )
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Links",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.messageLinks(in: arguments)
        }

        Tool(
            name: "mail_messages_attachments",
            description:
                "The attachments of one message, merged as the engine merges them: the MIME parts inside the message file, the index attachments table (attachment_id, name), and the files Mail saved beside the message. Each row has index (its position here), partId (pass it to mail_attachment_fetch), name, media type, whether Mail stores the part outside the message file, size, downloaded state, and stub flag. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    )
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Attachments",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let resolved = try await self.resolvedMessage(in: arguments)
            let identifier = resolved.identifier
            let entries = try await self.withMailIndex { reader, store in
                guard let row = try reader.row(forRowID: identifier.rowID),
                    row.mailboxRowID == identifier.mailboxID
                else {
                    throw Envelope.MailError.messageNotFound
                }
                let loaded = await self.loadedMessageParts(of: identifier, using: store)
                return try self.attachmentEntries(reader: reader, row: row, parts: loaded.parts)
            }
            return self.addingMatches(
                [
                    "@id": .string(identifier.description),
                    "attachment": .array(
                        entries.enumerated().map { index, entry in
                            [
                                "index": .int(index),
                                "partId": .string(entry.partID),
                                "name": entry.name.map(Value.string) ?? .null,
                                "encodingFormat": entry.contentType.map(Value.string) ?? .null,
                                "isStoredSeparately": .bool(entry.isStoredSeparately),
                                "size": entry.size.map { Value.int($0) } ?? .null,
                                "downloaded": .bool(entry.downloaded),
                                "stub": .bool(entry.stub),
                                "path": entry.path.flatMap { Value.string($0.path) } ?? .null,
                            ]
                        }
                    ),
                ],
                matches: resolved.matches
            )
        }

        Tool(
            name: "mail_messages_unsubscribe_info",
            description:
                "The unsubscribe read side for one message: the index's unsubscribe_type bitmask decoded (code, mailto, http, oneClick, flags, present, usable) when this store's index records the column, the List-Unsubscribe targets parsed from its headers (mailto and http, in order, duplicates removed), whether List-Unsubscribe-Post asks for one-click unsubscribe, and the accept/ignore decision Mail recorded in listUnsubscribeInfo.plist for the message's List-Id or sender. When the index has no unsubscribe_type column, type reports code null with present false and says so under unavailable; targets still come from the headers themselves. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:. This is iMCP+'s own answer to the engine's mail_unsubscribe_info tool, which it replaces; the name follows mail_messages_* because mail_unsubscribe_info is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    )
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Unsubscribe Info",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let resolved = try await self.resolvedMessage(in: arguments)
            let identifier = resolved.identifier
            let content = try await self.content(of: identifier)
            let headers = content.headers.map { (name: $0.name, value: $0.value) }
            let plist = try self.withMailData { mailData in
                self.readPlist(at: mailData.appendingPathComponent(MailPlists.listUnsubscribeInfoName))
            }
            let decisions = MailUnsubscribe.decodeDecisions(plist: plist)
            // The index bitmask, when this store records the column. A reader
            // failure keeps the Tier C answer (code null, unavailable note).
            let indexType =
                (try? self.withMailIndex { reader, _ in
                    try reader.unsubscribeType(messageRowID: identifier.rowID)
                }) ?? .notExposed
            var info =
                MailUnsubscribe.infoValue(
                    id: identifier.description,
                    headers: headers,
                    decisions: decisions,
                    indexType: indexType
                ).objectValue ?? [:]
            if let matches = resolved.matches {
                info["matches"] = .int(matches)
            }
            return .object(info)
        }

        Tool(
            name: "mail_messages_flagged",
            description:
                "Flagged messages from the Envelope Index, read directly (messages.flagged, with flag_color when the store records it). color filters by flag colour name (red, orange, yellow, green, blue, purple, gray) or its number 1-7, as the engine's mail_flagged does. The other list arguments match mail_messages_search: account, mailbox, all_mailboxes (accepted; flagged is already cross-mailbox), unread, since, limit (1-500, default 50), offset, fields, and threads (group by conversation, paging conversations). sort is received, or sent/display when the index records those dates. Rows carry flagged, flagColor, conversationId and threadRef. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "color": .string(
                        description: "Flag colour name or number 1-7"
                    ),
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; flagged messages are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; flagged messages are already cross-mailbox"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "threads": .boolean(
                        description: "Group by conversation_id, paging by conversation"
                    ),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Row detail: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Flagged Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let color = try self.flagColorCode(in: arguments)
            return try await self.indexList(
                arguments: arguments,
                predicate: .flagged(colorCode: color)
            )
        }

        Tool(
            name: "mail_messages_urgent",
            description:
                "Time-sensitive messages from the Envelope Index, read directly (messages.is_urgent = 1): Mail's urgent suggestions. The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes, unread, threads, since, limit, offset, sort, and fields. Rows carry timeSensitive true, the decorated category, primaryReason and any follow-up window. Refuses when the store's index has no is_urgent column. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; urgent messages are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; urgent messages are already cross-mailbox"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "threads": .boolean(
                        description: "Group by conversation_id, paging by conversation"
                    ),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Row detail: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Urgent Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.indexList(arguments: arguments, predicate: .urgent)
        }

        Tool(
            name: "mail_messages_follow_up",
            description:
                "Follow Up suggestions from the Envelope Index, read directly (message_global_data follow_up_start_date / follow_up_end_date): messages Mail suggests following up on. Each row carries its followUp window. The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes, unread, threads, since, limit, offset, sort, and fields. Refuses when the store's index has neither follow-up column. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; follow-up messages are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; follow-up messages are already cross-mailbox"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "threads": .boolean(
                        description: "Group by conversation_id, paging by conversation"
                    ),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Row detail: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Follow Up Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.indexList(arguments: arguments, predicate: .followUp)
        }

        Tool(
            name: "mail_thread",
            description:
                "One conversation from the Envelope Index, read directly: every message sharing a conversation_id, newest first, with unread and flagged counts and the sender addresses seen across it. id accepts a row's threadRef (conv:<conversation_id>), a message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>; for mid: and gid: the result says how many rows the reference named under matches and describes the first. bodies adds each message's text, cut at maxChars (default 20000). This is iMCP+'s own answer to the engine's mail_thread tool. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "threadRef (conv:<id>), a message @id, a bare row number, mid:<Message-ID>, or gid:<id>"
                    ),
                    "bodies": .boolean(description: "Include each message's text"),
                    "maxChars": .integer(
                        description: "With bodies: cut each text after this many characters (1 to 200000)",
                        minimum: 1,
                        maximum: 200_000
                    ),
                    "max_chars": .integer(
                        description: "The engine's spelling of maxChars",
                        minimum: 1,
                        maximum: 200_000
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Thread",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.thread(in: arguments)
        }

        Tool(
            name: "mail_categories",
            description:
                "Inbox category counts from the Envelope Index, read directly (message_global_data model_category / model_subcategory): counts, high-impact and temporary tallies per category type and subtype, plus the uncategorized count. Scoped like the engine's mail_categories: inbox mailboxes by default, narrowed by account (an @id or email) or mailbox (an @id, role, name, or url substring), widened by all_mailboxes, with unread and since filters. Category decoration follows the engine's: types primary, transactions, updates, promotions. Refuses when the store's index has no model_category column. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Count every mailbox instead of only inbox mailboxes"
                    ),
                    "allMailboxes": .boolean(
                        description: "Count every mailbox instead of only inbox mailboxes"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Categories",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.categoryCounts(in: arguments)
        }

        Tool(
            name: "mail_messages_high_impact",
            description:
                "High-impact messages from the Envelope Index, read directly (message_global_data model_high_impact = 1): messages Mail marked high-impact. The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes, unread, threads (group by conversation), since, limit (1-500, default 50), offset, sort (received, sent, display when the index records them), and fields. Rows carry highImpact true, the decorated category, primaryReason and any follow-up window. Refuses when the store's index has no model_high_impact column. This is iMCP+'s own answer to the engine's high-impact list command. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; high-impact messages are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; high-impact messages are already cross-mailbox"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "threads": .boolean(
                        description: "Group by conversation_id, paging by conversation"
                    ),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Row detail: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "High-Impact Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.highImpactList(in: arguments)
        }

        Tool(
            name: "mail_messages_send_later",
            description:
                "Send Later messages from the Envelope Index, read directly: messages with a non-zero message_global_data send_later_date, plus every row filed in a Send Later mailbox, as the engine's send-later command joins them. The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes, unread, threads (group by conversation), since, limit (1-500, default 50), offset, sort (received, sent, display when the index records them), and fields. Rows carry the decorated category, primaryReason and any follow-up window. When this store's index has no send_later_date column, only Send Later mailbox rows are listed and that is said under unavailable; when neither half can be named the tool refuses naming the column. This is iMCP+'s own answer to the engine's send-later list command. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Only this account: its @id or email from mail_accounts_list"
                    ),
                    "mailbox": .string(
                        description:
                            "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
                    ),
                    "all_mailboxes": .boolean(
                        description: "Accepted; send-later messages are already cross-mailbox"
                    ),
                    "allMailboxes": .boolean(
                        description: "Accepted; send-later messages are already cross-mailbox"
                    ),
                    "unread": .boolean(description: "Only unread messages"),
                    "threads": .boolean(
                        description: "Group by conversation_id, paging by conversation"
                    ),
                    "since": .string(
                        description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                    "sort": .string(
                        description:
                            "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                        enum: ["received", "sent", "display"]
                    ),
                    "fields": .string(
                        description: "Row detail: minimal, standard (default), or full",
                        enum: ["minimal", "standard", "full"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Later Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.sendLaterList(in: arguments)
        }

        Tool(
            name: "mail_businesses_list",
            description:
                "Businesses and brands Mail recognizes, from the Envelope Index businesses table, read directly: every column this store records for each row, with id from the row identifier when the table has no id column of its own. search matches text in address_comment, domain, localized_brand_name, and name (each only when this store records the column) or in the row identifier as text, as the engine's businesses command does. limit (1-500, default 50) and offset page the rows in row order; count is the exact number of matching rows. Refuses when the store's index has no businesses table. This is iMCP+'s own answer to the engine's businesses command; the name carries _list because mail_businesses is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "search": .string(
                        description: "Only rows whose brand text or row identifier contains this text"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Businesses",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.businessesList(in: arguments)
        }

        Tool(
            name: "mail_senders_list",
            description:
                "Senders Mail records, from the Envelope Index senders table, read directly: every column this store records for each sender, with id from the row identifier when the table has no id column of its own, plus bucket and userInitiated under those spellings. search matches contact_identifier and, through sender_addresses, the sender's addresses and their comments, keeping each sender once, as the engine's senders command does; a sender matched only through an address needs this store's sender_addresses and addresses tables, and matches nothing when they are absent. limit (1-500, default 50) and offset page the rows in row order; count is the exact number of matching rows. Refuses when the store's index has no senders table. This is iMCP+'s own answer to the engine's senders command; the name carries _list because mail_senders is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "search": .string(
                        description: "Only senders whose contact identifier or addresses contain this text"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Senders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.sendersList(in: arguments)
        }

        Tool(
            name: "mail_vips_list",
            description:
                "VIP senders and VIP mailbox unread counts from VIPs.plist and VIPMailboxes.plist in the scoped Mail folder: each VIP's key, email, and name as Mail records them (any other stored fields under raw), and each VIP mailbox with its unread count. Absent plists answer empty lists. This is iMCP+'s own answer to the engine's vips command; the name carries _list because mail_vips is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail VIPs",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            try self.vipsList()
        }

        Tool(
            name: "mail_flags_list",
            description:
                "Flag mailboxes from FlagMailboxes.plist in the scoped Mail folder: each flag's id (parsed from its flag-<n> key when it carries one), key, and unread count, sorted by id then key. When Mail's preferences name the flag colours and can be read, each named flag also carries name and nameSource prefs; unreadable preferences leave the rows unnamed, never guessed. This is iMCP+'s own answer to the engine's flags command; the name carries _list because mail_flags is the engine name. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Flags",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            try self.flagsList()
        }

        Tool(
            name: "mail_index_schema",
            description:
                "A census of this store's Envelope Index: the store's schema version label, UUID, and properties; every table with its columns and row count; which optional columns the store records; which feature reads the schema supports (categories, high-impact, send-later dates, events, rich links, and the rest, with bodyIndex false because body search scans on demand and keeps no index to build); and warnings for missing required tables, an unknown schema version, or a table whose count could not be read. This is iMCP+'s own answer to the engine's schema command. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Index Schema",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ -> Value in
            try self.indexSchema()
        }

        Tool(
            name: "mail_messages_events",
            description:
                "Calendar events for one message from the Envelope Index and its own iCalendar parts, read directly: the events table's rows for the message first (source table, with start, end, location, all-day, uid, and response-requested), then the VEVENTs declared in its text/calendar or application/ics parts and .ics attachments (source text/calendar, with uid, summary, location, start, end, and description as stored). When this store's index has no events table that half is named under unavailable and the parts still answer. A message with no local file and no table events is partial with bodyAvailability not_downloaded. id accepts a mail_messages_search @id, a bare row number, mid:, or gid:, as mail_messages_read does. This is iMCP+'s own answer to the engine's events command. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "Message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<id>"
                    )
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Message Events",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.messageEvents(in: arguments)
        }

        Tool(
            name: "mail_summaries",
            description:
                "Apple Intelligence generated summaries from the Envelope Index, read directly: the generated_summaries blob behind message_global_data.generated_summary, decoded to topLine and synopsis. With id (a message @id, a bare row number, mid:, or gid:) it returns that message's summary; without id it lists messages that have one, newest first, with limit, offset, and an optional account scope. A message with no decodable summary reports topLine and synopsis as null, with an unavailable note when this store's index has no summary columns at all. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Optional message @id, bare row number, mid:<Message-ID>, or gid:<id>"
                    ),
                    "account": .string(
                        description:
                            "List form only: only this account, its @id or email from mail_accounts_list"
                    ),
                    "limit": .integer(
                        description: "Maximum rows to return (1 to 500, default 50)",
                        default: .int(50),
                        minimum: 1,
                        maximum: maximumToolLimit
                    ),
                    "offset": .integer(
                        description: "Skip the first N matching rows (0 to 100000)",
                        default: .int(0),
                        minimum: 0,
                        maximum: maximumOffset
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Summaries",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.summaries(in: arguments)
        }

        Tool(
            name: "mail_inbox",
            description:
                "Inbox messages from the Envelope Index, read directly: inbox-role mailboxes by default (roles corrected by the account's special-mailbox settings when the Accounts grant is on), narrowed by account or mailbox, widened by all_mailboxes. category picks the engine's inbox categories: primary (category primary or time-sensitive), transactions, updates, promotions, uncategorized, or all (default). The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes, unread, threads (group by conversation), since, limit (1-500, default 50), offset, sort (received, sent, display when the index records them), and fields. Rows carry the decorated category, primaryReason for primary/all, and any follow-up window. Refuses a category this store's index cannot name. This is iMCP+'s own answer to the engine's mail_inbox tool, which it replaces. Requires folder access.",
            inputSchema: .object(
                properties: self.inboxListProperties(),
                additionalProperties: false
            ),
            annotations: .init(
                title: "Inbox Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.inboxList(in: arguments)
        }

        Tool(
            name: "mail_drafts",
            description:
                "Draft messages from the Envelope Index, read directly: drafts-role mailboxes plus every message carrying the draft flag (messages.flags & 64), wherever Mail filed it, as the engine's mail_drafts lists them. The list arguments match mail_messages_flagged: account, mailbox, all_mailboxes (accepted; drafts are already cross-mailbox), unread, threads, since, limit (1-500, default 50), offset, sort, and fields. When this store's index has no flags column, only drafts-role mailboxes can be named and that is said under unavailable. This is iMCP+'s own answer to the engine's mail_drafts tool, which it replaces. Requires folder access.",
            inputSchema: .object(
                properties: self.inboxListProperties(includeCategory: false),
                additionalProperties: false
            ),
            annotations: .init(
                title: "Draft Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.draftsList(in: arguments)
        }

        Tool(
            name: "mail_messages_in_mailbox",
            description:
                "The messages in one mailbox, read directly from the Envelope Index: mailbox names the mailbox (an @id from mail_mailboxes_list, a role, a name, or a url substring, required) and the other list arguments match mail_messages_flagged: account, all_mailboxes (accepted; the named mailbox governs), unread, threads (group by conversation), since, limit (1-500, default 50), offset, sort (received, sent, display when the index records them), and fields. Deleted rows are kept only when every matched mailbox is a trash mailbox, as the engine keeps them. This is iMCP+'s own answer to the engine's mailbox command, reachable through mail_run, which it replaces. Requires folder access.",
            inputSchema: .object(
                properties: self.inboxListProperties(includeCategory: false),
                required: ["mailbox"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail in Mailbox",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.inMailboxList(in: arguments)
        }

        Tool(
            name: "mail_show",
            description:
                "One message in full, as the engine's mail_show reports it and iMCP+ shapes it: the full index row (flags decoded, category, labels, recipients), its body text (html returns the HTML source instead), bodyFormat, truncated, bodyAvailability (not_downloaded when Mail has no local file for it, never an empty body claimed as ok), the .emlx path and kind when the locator resolves one, and its merged attachment list. id accepts a mail_messages_search @id, a bare row number, mid:, or gid: (a mid:/gid: naming several rows describes the lowest and says so under matches). maxChars cuts the body (default 20000). Fields this store's index or files do not record are named under unavailable. This is iMCP+'s own answer to the engine's mail_show tool, which it replaces. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "Message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<id>"
                    ),
                    "html": .boolean(
                        description: "Return the HTML source instead of plain text when Mail kept an HTML part"
                    ),
                    "maxChars": .integer(
                        description: "Cut the body after this many characters (1 to 200000, default 20000)",
                        minimum: 1,
                        maximum: 200_000
                    ),
                    "max_chars": .integer(
                        description: "The engine's spelling of maxChars",
                        minimum: 1,
                        maximum: 200_000
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Show Mail Message",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.messageShow(in: arguments)
        }

        Tool(
            name: "mail_info",
            description:
                "The full record for one message, as the engine's mail_info reports it and iMCP+ shapes it: the full index row (flags, category, labels, recipients), the .emlx path, kind and trailer when resolvable, the server_messages state (junk level, draft/forwarded/redirected, remote id), rich links, calendar events from the index events table, the decoded generated summary, headers, and attachments. Fields this store's index does not record (no server_messages, events, rich-link or summary tables) are null and named under unavailable, never estimated. all lists every row a mid:/gid: id names, in every mailbox, with where each is filed and no content. A message with no local file is partial with bodyAvailability not_downloaded. This is iMCP+'s own answer to the engine's mail_info tool, which it replaces. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "Message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<id>"
                    ),
                    "all": .boolean(description: "List every row the id names instead of describing one"),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Message Info",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.messageInfo(in: arguments)
        }

        Tool(
            name: "mail_attachment_fetch",
            description:
                "One attachment's bytes, by the partId mail_messages_attachments lists: the MediaObject like messages_attachment_read, base64, with name, media type, size, sha256, and whether Mail fetched the part. Bytes come from the file Mail saved beside the message or from the fully downloaded MIME part inside the message file; a part Mail has not downloaded is reported not_downloaded, never fetched, and a part over maxBytes (default 256 KiB, at most 4 MiB, as the engine's mail_attachment_fetch) is reported too_large with no bytes. output content returns an image or audio file as MCP content instead; other files fall back to object. Saving attachments into a caller-named directory (the engine's attachments --save, reachable through mail_run) is deliberately not offered: a directory a client names bypasses iMCP's read roots, so the bytes come back here instead. id accepts a message @id, a bare row number, mid:, or gid:. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message @id, bare row number, mid:<Message-ID>, or gid:<id>"
                    ),
                    "part": .string(
                        description: "partId, as mail_messages_attachments lists it"
                    ),
                    "maxBytes": .integer(
                        description: "Largest file to return (1 to 4194304, default 262144)",
                        default: .int(262_144),
                        minimum: 1,
                        maximum: 4_194_304
                    ),
                    "max_bytes": .integer(
                        description: "The engine's spelling of maxBytes",
                        minimum: 1,
                        maximum: 4_194_304
                    ),
                    "output": .string(
                        description:
                            "object: a MediaObject with base64 content. content: an image or audio file as MCP content (other files fall back to object)",
                        default: "object",
                        enum: ["object", "content"]
                    ),
                ],
                required: ["id", "part"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Mail Attachment",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try await self.attachmentFetch(in: arguments)
        }

        Tool(
            name: "mail_messages_archive",
            description:
                "Archive messages by moving them in Apple Mail to their account's archive mailbox (or to the mailbox named). This changes mail in Mail and syncs it. Each id is an @id from mail_messages_search (bare row numbers and mid:<Message-ID> are also accepted; gid: is refused because the Envelope index does not expose a global message id). Every message is resolved and checked in Mail before any change, and the change is read back; a row reports changed, verified, and any new @id. Refused for Gmail-label accounts (Mail's scripting interface can add a Gmail label but never remove one, so the message would end up in two places) and refused when the destination is one of Superhuman's state labels. expect, when given, has one object per id in the same order — {\"id\": <row number or @id>, \"mailbox\": <mailbox @id, role, or name>, \"messageID\": \"...\", \"isRead\": true|false} — and nothing changes unless every message still matches it. account only checks which account each message is in; it never moves a message to another account. Home-mailbox note: the @id's mailbox component is the message's home mailbox (Envelope, imcp_plus#38); a Gmail message visible under several labels is addressed through its home mailbox only.",
            inputSchema: .object(
                properties: [
                    "ids": .array(
                        items: .string(
                            description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                        ),
                        minItems: 1,
                        maxItems: 100
                    ),
                    "account": .string(
                        description:
                            "Refuse unless each message is in this account: its @id or email from mail_accounts_list. It never moves a message to another account."
                    ),
                    "mailbox": .string(
                        description:
                            "Archive somewhere other than the account's archive mailbox: a mailbox @id from mail_mailboxes_list, a role, or a name."
                    ),
                    "expect": MailWriteSchemas.expectEach,
                ],
                required: ["ids"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Archive Mail",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            let ids = try self.messageIDsArg(in: arguments)
            let expectations = try self.expectationsArg(in: arguments, count: ids.count)
            return try await self.changeMessages(
                tokens: ids,
                action: .archive(mailboxToken: try self.argument("mailbox", in: arguments, as: \.stringValue)),
                account: try self.argument("account", in: arguments, as: \.stringValue),
                expectations: expectations
            )
        }

        Tool(
            name: "mail_messages_move",
            description:
                "Move messages in Apple Mail into the named mailbox. This changes mail in Mail and syncs it. ids and expect mean what mail_messages_archive says they mean. mailbox (required) is the destination: a mailbox @id from mail_mailboxes_list, a role, or a name, resolving to exactly one mailbox. Refused for Gmail-label accounts and for Superhuman's state labels, for the reasons mail_messages_archive gives. A moved message gets a new @id; the result reports it when the destination scan finds the message, and verified says whether Mail's own read-back after the move agreed.",
            inputSchema: .object(
                properties: [
                    "ids": .array(
                        items: .string(
                            description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                        ),
                        minItems: 1,
                        maxItems: 100
                    ),
                    "mailbox": .string(
                        description:
                            "Destination mailbox: an @id from mail_mailboxes_list, a role (inbox, drafts, sent, junk, trash, archive, all-mail, outbox, send-later), or a name. Must resolve to exactly one mailbox."
                    ),
                    "account": .string(
                        description:
                            "Refuse unless each message is in this account: its @id or email from mail_accounts_list. It never moves a message to another account."
                    ),
                    "expect": MailWriteSchemas.expectEach,
                ],
                required: ["ids", "mailbox"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Move Mail",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            let ids = try self.messageIDsArg(in: arguments)
            guard let mailbox = try self.argument("mailbox", in: arguments, as: \.stringValue), !mailbox.isEmpty else {
                throw MailError.invalidArgument("mailbox is required: name the destination mailbox")
            }
            let expectations = try self.expectationsArg(in: arguments, count: ids.count)
            return try await self.changeMessages(
                tokens: ids,
                action: .move(mailboxToken: mailbox),
                account: try self.argument("account", in: arguments, as: \.stringValue),
                expectations: expectations
            )
        }

        Tool(
            name: "mail_messages_flag",
            description:
                "Flag messages in Apple Mail, or clear the flag with flagged false. Mail picks the flag colour: the engine measured that setting a colour over Apple events (flag index) reaches neither Gmail nor iCloud messages, so no colour argument is offered. ids and expect mean what mail_messages_archive says they mean. The Envelope index does not expose the flagged state, so the read-back is Mail's own answer after the change, and the result says so.",
            inputSchema: .object(
                properties: [
                    "ids": .array(
                        items: .string(
                            description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                        ),
                        minItems: 1,
                        maxItems: 100
                    ),
                    "flagged": .boolean(
                        description: "True to flag, false to clear the flag. Default true.",
                        default: true
                    ),
                    "account": .string(
                        description:
                            "Refuse unless each message is in this account: its @id or email from mail_accounts_list."
                    ),
                    "expect": MailWriteSchemas.expectEach,
                ],
                required: ["ids"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Flag Mail",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            let ids = try self.messageIDsArg(in: arguments)
            let expectations = try self.expectationsArg(in: arguments, count: ids.count)
            return try await self.changeMessages(
                tokens: ids,
                action: .setFlagged(try self.argument("flagged", in: arguments, as: \.boolValue) ?? true),
                account: try self.argument("account", in: arguments, as: \.stringValue),
                expectations: expectations
            )
        }

        Tool(
            name: "mail_messages_mark_read",
            description:
                "Mark messages read in Apple Mail, or unread with read false. ids and expect mean what mail_messages_archive says they mean. The result is read back twice where the index allows: Mail's own read status after the change, and a fresh Envelope record for the read state (Envelope exposes isRead but not the flagged state).",
            inputSchema: .object(
                properties: [
                    "ids": .array(
                        items: .string(
                            description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                        ),
                        minItems: 1,
                        maxItems: 100
                    ),
                    "read": .boolean(
                        description: "True to mark read, false to mark unread. Default true.",
                        default: true
                    ),
                    "account": .string(
                        description:
                            "Refuse unless each message is in this account: its @id or email from mail_accounts_list."
                    ),
                    "expect": MailWriteSchemas.expectEach,
                ],
                required: ["ids"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mark Mail Read",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            let ids = try self.messageIDsArg(in: arguments)
            let expectations = try self.expectationsArg(in: arguments, count: ids.count)
            return try await self.changeMessages(
                tokens: ids,
                action: .setRead(try self.argument("read", in: arguments, as: \.boolValue) ?? true),
                account: try self.argument("account", in: arguments, as: \.stringValue),
                expectations: expectations
            )
        }

        Tool(
            name: "mail_mailboxes_create",
            description:
                "Make one mailbox in a Mail account, as Apple Mail does, and read it back. A path that already exists is reported and left alone; missing levels of a nested path are created. account is the account name as Mail names it, its @id or email from mail_accounts_list, or \"On My Mac\". name separates levels with /, as in Receipts/2026. Refused inside Gmail's [Gmail] folder and for Superhuman's state labels. Mailboxes are neither renamed nor deleted here.",
            inputSchema: .object(
                properties: [
                    "account": .string(
                        description: "Account name as Mail names it, its @id or email, or \"On My Mac\"."
                    ),
                    "name": .string(
                        description: "Mailbox path; separate levels with /, as in Receipts/2026.",
                        maxLength: 255
                    ),
                ],
                required: ["account", "name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Mailbox",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let account = try self.argument("account", in: arguments, as: \.stringValue), !account.isEmpty,
                let name = try self.argument("name", in: arguments, as: \.stringValue)
            else {
                throw MailError.invalidArgument("account and name are required")
            }
            return try await MailMailboxWrites.create(
                runner: self.scriptRunner,
                writesEnabled: self.areMailWritesEnabled,
                name: name,
                account: account
            )
        }

        Tool(
            name: "mail_draft_create",
            description:
                "Save a new draft in Apple Mail. It is never sent. Calling this twice leaves two drafts unless both calls pass the same request_id. attachments are inline objects {\"name\": \"file.pdf\", \"content_base64\": \"...\"} (contentBase64 is also accepted); a path is refused, because a sandboxed caller cannot hand Mail a file it may name. At most 20 attachments, 15 MB each, 18 MB in all, as the engine allows. template starts from a saved template (see mail_templates_list); every {{placeholder}} must have a value in variables, and fields given here win over the template's. The saved draft is read back through Mail scripting (subject, content, recipients, attachment names); the result's draftId is a best-effort Envelope find in Drafts afterwards, or null. Staged attachment files are written under iMCP's Application Support folder for Mail to read; if Mail cannot read that folder the read-back will say so.",
            inputSchema: .object(
                properties: [
                    "to": .array(
                        items: .string(
                            description: "Recipient address, optionally a display name with an address in <>."
                        ),
                        maxItems: 100
                    ),
                    "cc": .array(items: .string(description: "Carbon-copy address."), maxItems: 100),
                    "bcc": .array(items: .string(description: "Blind carbon-copy address."), maxItems: 100),
                    "subject": .string(description: "Subject line.", maxLength: 2048),
                    "body": .string(description: "Message body, as plain text.", maxLength: 100_000),
                    "account": .string(
                        description:
                            "Send from this account, as Mail names it or by an address it owns. Refused when the account is unknown, names more than one account, or has no address."
                    ),
                    "attachments": MailWriteSchemas.attachments,
                    "template": .string(description: "A saved template to start from.", maxLength: 64),
                    "variables": MailWriteSchemas.variables,
                    "request_id": MailWriteSchemas.requestID,
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Mail Draft",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            let request = try self.draftFieldsArg(in: arguments)
            let attachments = try self.attachmentsArg(in: arguments)
            return try await self.createDraft(
                request: request,
                attachments: attachments
            )
        }

        Tool(
            name: "mail_reply_draft",
            description:
                "Save a reply to one message as a draft in Apple Mail, never sent. Mail sets the subject, the recipients (Reply-To before From; with all, everyone else too, minus the person's own addresses) and the threading headers (In-Reply-To, References) itself, by replying through Mail scripting; body goes above a quote of the original. Refused when the message is itself in Drafts or Outbox: Mail cannot reply to a draft. expect is one object as mail_messages_archive describes it. request_id dedupes like mail_draft_create. The draft is read back through scripting; threading is reported only when the saved draft's source could be read and names the original's Message-ID, else null with a warning — never guessed.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                    ),
                    "body": .string(
                        description: "Reply text, plain. The original is quoted under it.",
                        maxLength: 100_000
                    ),
                    "all": .boolean(description: "Reply to everyone, as Reply All does.", default: false),
                    "cc": .array(items: .string(description: "Extra carbon-copy address."), maxItems: 100),
                    "bcc": .array(items: .string(description: "Extra blind carbon-copy address."), maxItems: 100),
                    "attachments": MailWriteSchemas.attachments,
                    "account": .string(
                        description:
                            "Refuse unless the message is in this account: its @id or email from mail_accounts_list, or the name Mail gives it. Mail replies from the account that received the message."
                    ),
                    "request_id": MailWriteSchemas.requestID,
                    "expect": MailWriteSchemas.expectOne,
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Mail Reply Draft",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let id = try self.argument("id", in: arguments, as: \.stringValue), !id.isEmpty else {
                throw MailError.invalidArgument("id is required")
            }
            return try await self.replyDraft(id: id, arguments: arguments)
        }

        Tool(
            name: "mail_forward_draft",
            description:
                "Save a forward of one message as a draft in Apple Mail, never sent. to is required. The original's headers and text follow body, as Mail's own forward makes them. Attachment carry-over: when body is given, the forward's text is set as a whole, and measured Mail behaviour (the engine's finding) is that Mail drops the attachments it carried into the forward at that moment; the Envelope index holds no attachment bytes to re-attach, so each of the original's attachments is then reported per file as not carried. With no body, Mail's own forward text and carried attachments are kept, and the read-back names what arrived. Refused for a message that is itself a draft. expect and request_id mean what mail_reply_draft says they mean.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
                    ),
                    "to": .array(items: .string(description: "Recipient address."), minItems: 1, maxItems: 100),
                    "cc": .array(items: .string(description: "Carbon-copy address."), maxItems: 100),
                    "bcc": .array(items: .string(description: "Blind carbon-copy address."), maxItems: 100),
                    "body": .string(description: "Text above the forwarded message, plain.", maxLength: 100_000),
                    "attachments": MailWriteSchemas.attachments,
                    "account": .string(
                        description:
                            "Refuse unless the message is in this account: its @id or email, or the name Mail gives it."
                    ),
                    "request_id": MailWriteSchemas.requestID,
                    "expect": MailWriteSchemas.expectOne,
                ],
                required: ["id", "to"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Mail Forward Draft",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let id = try self.argument("id", in: arguments, as: \.stringValue), !id.isEmpty else {
                throw MailError.invalidArgument("id is required")
            }
            return try await self.forwardDraft(id: id, arguments: arguments)
        }

        Tool(
            name: "mail_rule_set_enabled",
            description:
                "Turn one Mail rule on or off by its exact name, as mail_rules_list prints it, and read the state back through Apple Mail scripting. Refused when no rule or two rules share the name, or when Mail is not running; nothing is changed by a refusal.",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "The rule's exact name, as mail_rules_list prints it.",
                        maxLength: 512
                    ),
                    "enabled": .boolean(description: "True to turn it on, false to turn it off."),
                ],
                required: ["name", "enabled"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Set Mail Rule Enabled",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let name = try self.argument("name", in: arguments, as: \.stringValue), !name.isEmpty,
                let enabled = try self.argument("enabled", in: arguments, as: \.boolValue)
            else {
                throw MailError.invalidArgument("name (the rule's exact name) and enabled are required")
            }
            return try await self.setRuleEnabled(name: name, enabled: enabled)
        }

        Tool(
            name: "mail_templates_list",
            description:
                "List the draft templates iMCP keeps (not Mail's), each with its placeholders. With name, show one template in full. With name and variables, preview it filled in, with any missing placeholders; nothing is saved. This is iMCP+'s own answer to the engine's mail_templates tool, which it replaces; the name carries _list because mail_templates is the engine name.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Template name. Omit to list every template.", maxLength: 64),
                    "variables": MailWriteSchemas.variables,
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Templates",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let variables = try self.variablesArg(in: arguments)
            if let name = try self.argument("name", in: arguments, as: \.stringValue), !name.isEmpty {
                let template = try self.templateStore.load(name)
                if variables != nil {
                    let preview = MailTemplates.render(template, variables: variables ?? [:])
                    return [
                        "status": .string(preview.missing.isEmpty ? "ok" : "partial"),
                        "name": .string(name),
                        "preview": preview.fields.value,
                        "missing": .array(preview.missing.map(Value.string)),
                        "unusedVariables": .array(preview.unused.map(Value.string)),
                        "ready": .bool(preview.missing.isEmpty),
                    ]
                }
                return [
                    "status": .string("ok"),
                    "template": template.value(name: name),
                ]
            }
            let templates = self.templateStore.list()
            return [
                "status": .string("ok"),
                "count": .int(templates.count),
                "templates": .array(templates),
            ]
        }

        Tool(
            name: "mail_template_save",
            description:
                "Save a draft template in iMCP's own storage, never in Mail. Any field can carry {{name}} placeholders. Refused if the name exists, unless replace is true. Use it with mail_draft_create's template and variables. This is iMCP+'s own answer to the engine's mail_template_save tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description:
                            "Up to 64 letters, digits, spaces and . _ -, starting with a letter or digit.",
                        maxLength: 64
                    ),
                    "subject": .string(description: "Subject line.", maxLength: 2048),
                    "body": .string(description: "Body, plain text.", maxLength: 100_000),
                    "to": .array(items: .string(description: "Recipient address."), maxItems: 100),
                    "cc": .array(items: .string(description: "Carbon-copy address."), maxItems: 100),
                    "bcc": .array(items: .string(description: "Blind carbon-copy address."), maxItems: 100),
                    "account": .string(description: "Account to send from, as mail_draft_create takes it."),
                    "replace": .boolean(description: "Overwrite a template of the same name.", default: false),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Mail Template",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let name = try self.argument("name", in: arguments, as: \.stringValue) else {
                throw MailError.invalidArgument("name is required")
            }
            let template = try self.templateStore.save(
                name: name,
                fields: MailTemplateFields(
                    subject: try self.argument("subject", in: arguments, as: \.stringValue),
                    body: try self.argument("body", in: arguments, as: \.stringValue),
                    to: try self.stringArrayArg("to", in: arguments),
                    cc: try self.stringArrayArg("cc", in: arguments),
                    bcc: try self.stringArrayArg("bcc", in: arguments),
                    account: try self.argument("account", in: arguments, as: \.stringValue)
                ),
                replace: try self.argument("replace", in: arguments, as: \.boolValue) ?? false
            )
            return [
                "status": .string("ok"),
                "template": template.value(name: name),
            ]
        }

        Tool(
            name: "mail_template_delete",
            description:
                "Delete one draft template from iMCP's own storage, never from Mail. Refused when no template of that name exists. This replaces the engine's `template delete` command; the engine's templates are kept in a different app's container and are not touched.",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "The template's name, as mail_templates_list prints it.",
                        maxLength: 64
                    )
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Mail Template",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try self.requireWritesEnabled()
            guard let name = try self.argument("name", in: arguments, as: \.stringValue), !name.isEmpty else {
                throw MailError.invalidArgument("name is required")
            }
            try self.templateStore.delete(name)
            return [
                "status": .string("ok"),
                "deleted": .string(name),
            ]
        }

        Tool(
            name: "mail_messages_open",
            description:
                "Show one message in Apple Mail. The message is resolved in its home mailbox and verified (ROWID, subject, sender, received second, Message-ID when known) before Mail is asked to open it; an ambiguous or changed message refuses and nothing opens. A message with no Message-ID header opens too: the engine's open command, which follows a message:// deep link, cannot name those. This is iMCP+'s own answer to the engine's open command, which it replaces. Needs folder access and Mail's Automation permission.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "Message @id from mail_messages_search, a bare row number, or mid:<Message-ID>, as mail_messages_read takes."
                    )
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Open Mail Message",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.requireWritesEnabled()
            guard let id = try self.argument("id", in: arguments, as: \.stringValue), !id.isEmpty else {
                throw MailError.invalidArgument("id is required")
            }
            return try await self.openMessage(id: id)
        }

        Tool(
            name: "mail_compose",
            description: "Open a compose URL in the default email app. Does not save or send a message.",
            inputSchema: .object(
                properties: [
                    "to": .string(
                        description: "Comma-separated recipient addresses"
                    ),
                    "cc": .string(
                        description: "Comma-separated CC addresses"
                    ),
                    "bcc": .string(
                        description: "Comma-separated BCC addresses"
                    ),
                    "subject": .string(),
                    "body": .string(
                        description: "Plain-text body"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Compose Mail",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments -> Value in
            let composition = MailComposition(
                to: try self.argument("to", in: arguments, as: \.stringValue),
                cc: try self.argument("cc", in: arguments, as: \.stringValue),
                bcc: try self.argument("bcc", in: arguments, as: \.stringValue),
                subject: try self.argument("subject", in: arguments, as: \.stringValue),
                body: try self.argument("body", in: arguments, as: \.stringValue)
            )

            log.debug("Opening a compose URL in the default email app")
            try composition.open(using: NSWorkspace.shared.open)

            return [
                "@context": "https://schema.org",
                "@type": "CommunicateAction",
                "description":
                    "Opened the compose URL in the default email app. No message was saved or sent by iMCP+.",
            ]
        }
    }

    /// Returns an optional argument, or throws if it is present with the wrong type.
    private func argument<T>(
        _ name: String,
        in arguments: [String: Value],
        as transform: (Value) -> T?
    ) throws -> T? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let result = transform(value) else {
            throw MailError.invalidArgument("\(name) has the wrong type")
        }
        return result
    }

    /// Returns the named view argument, recent when omitted.
    private func mailView(in arguments: [String: Value]) throws -> MailView {
        guard let raw = try argument("view", in: arguments, as: \.stringValue) else { return .recent }
        guard let view = MailView(rawValue: raw) else {
            throw MailError.invalidArgument("view must be recent, unread, inbox, or drafts")
        }
        return view
    }

    /// The engine's common list arguments, mapped onto Envelope.
    ///
    /// `since` becomes a received-date lower bound (the later of it and any
    /// `start`), `unread` becomes isRead false, `offset` is a count of
    /// matching rows to skip, and `limit` may exceed Envelope's 100 because
    /// the caller pages. `sort` sent and display refuse: Envelope exposes
    /// only the received date. `threads` is returned for the caller to
    /// refuse; grouping by conversation is not faked.
    private func listOptions(in arguments: [String: Value], defaultLimit: Int) throws -> MailListOptions {
        let allMailboxes =
            try argument("allMailboxes", in: arguments, as: \.boolValue)
            ?? argument("all_mailboxes", in: arguments, as: \.boolValue) ?? false
        var since: Date?
        if let raw = try argument("since", in: arguments, as: \.stringValue) {
            guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: raw) else {
                throw MailError.invalidArgument("since must be YYYY-MM-DD or an ISO 8601 date")
            }
            since = Calendar.current.normalizedStartDate(from: parsed.date, isDateOnly: parsed.isDateOnly)
        }
        let sortRaw = try argument("sort", in: arguments, as: \.stringValue)
        if let sortRaw, sortRaw != "received" {
            throw MailError.invalidArgument(
                "sort \(sortRaw) is refused: the Envelope index exposes only the received date, so sorting by sent or display date cannot be answered faithfully. Use sort received."
            )
        }
        let fieldsRaw = try argument("fields", in: arguments, as: \.stringValue) ?? "standard"
        guard let fields = MailSearchFields(rawValue: fieldsRaw) else {
            throw MailError.invalidArgument("fields must be minimal, standard, or full")
        }
        let limit = try argument("limit", in: arguments, as: \.intValue) ?? defaultLimit
        guard (1 ... maximumToolLimit).contains(limit) else {
            throw MailError.invalidArgument("limit must be 1 through 500")
        }
        let offset = try argument("offset", in: arguments, as: \.intValue) ?? 0
        guard (0 ... maximumOffset).contains(offset) else {
            throw MailError.invalidArgument("offset must be 0 through 100000")
        }
        return MailListOptions(
            account: try argument("account", in: arguments, as: \.stringValue),
            mailbox: try argument("mailbox", in: arguments, as: \.stringValue),
            allMailboxes: allMailboxes,
            unreadOnly: try argument("unread", in: arguments, as: \.boolValue) ?? false,
            threads: try argument("threads", in: arguments, as: \.boolValue) ?? false,
            since: since,
            limit: limit,
            offset: offset,
            fields: fields
        )
    }

    /// Searches by scanning Envelope pages newest-first, keeping the rows
    /// the role view or a multi-mailbox scope keeps and skipping `offset`
    /// matching rows. The scan stops when the limit fills, the stream ends,
    /// or offset + limit + 2000 messages have been scanned; a stopped scan's
    /// cursor continues it after the last message examined.
    private func scopedSearch(
        _ baseRequest: Envelope.Message.FetchRequest,
        role: MailMailboxRole?,
        mailboxRowIDs: Set<Int64>?,
        offset: Int,
        limit: Int,
        fields: MailSearchFields
    ) async throws -> Value {
        return try await withStore { store in
            let rolesByRowID: [Int64: MailMailboxRole]
            if role != nil {
                let mailboxes = try await store.mailboxes()
                rolesByRowID = MailViews.rolesByMailboxRowID(mailboxes.map { ($0.id.rowID, $0.role) })
            } else {
                rolesByRowID = [:]
            }
            // A single resolved mailbox rides the Envelope mailboxID filter
            // (labels included); several match on the home mailbox only.
            let homeMailboxFilter: Set<Int64>? =
                mailboxRowIDs.flatMap { $0.count == 1 ? nil : $0 }
            var request = baseRequest
            request.limit = maximumLimit
            let scanCap = offset + limit + MailViews.maximumRoleViewScan
            var collected: [Envelope.Message] = []
            var lastScanned: Envelope.Message?
            var exhausted = false
            var scanned = 0
            var skipped = 0
            while collected.count < limit, scanned < scanCap {
                let page = try await store.search(request)
                scanned += page.records.count
                for message in page.records {
                    lastScanned = message
                    if let role,
                        !MailViews.matches(
                            MailViews.Row(mailboxRowID: message.id.mailboxID, isRead: message.isRead),
                            role: role,
                            rolesByRowID: rolesByRowID
                        )
                    {
                        continue
                    }
                    if let homeMailboxFilter, !homeMailboxFilter.contains(message.id.mailboxID) {
                        continue
                    }
                    if skipped < offset {
                        skipped += 1
                        continue
                    }
                    collected.append(message)
                    if collected.count >= limit { break }
                }
                if page.records.isEmpty {
                    exhausted = true
                    break
                }
                if collected.count >= limit {
                    // The cursor continues after the last message examined, matching or not.
                    if page.nextCursor == nil, lastScanned?.id == page.records.last?.id {
                        exhausted = true
                    }
                    break
                }
                guard let nextCursor = page.nextCursor else {
                    exhausted = true
                    break
                }
                request.cursor = nextCursor
            }
            let nextCursor =
                exhausted ? nil : lastScanned.map { Envelope.Message.FetchRequest.Cursor(after: $0) }
            // The scope count is exact only when Envelope applied the whole
            // scope itself: no role filter and at most one mailbox.
            var indexedMessageCount: Int?
            if role == nil, mailboxRowIDs.map({ $0.count <= 1 }) ?? true {
                var countRequest = baseRequest
                countRequest.limit = 1
                countRequest.cursor = nil
                indexedMessageCount = (try? await store.search(countRequest)).flatMap { $0.indexedMessageCount }
            }
            return Envelope.Store.SearchResult.pageValue(
                records: collected,
                nextCursor: nextCursor,
                indexedMessageCount: indexedMessageCount,
                fields: fields
            )
        }
    }

    /// Returns the optional maxChars argument, within the engine's bounds.
    private func maxChars(in arguments: [String: Value]) throws -> Int? {
        guard let value = try argument("maxChars", in: arguments, as: \.intValue) else { return nil }
        guard (1 ... 200_000).contains(value) else {
            throw MailError.invalidArgument("maxChars must be 1 through 200000")
        }
        return value
    }

    /// Reads and parses one message's content.
    /// The store closes its database connection before it reads the message file.
    private func content(of identifier: Envelope.Message.Identifier) async throws -> Envelope.Content {
        try await withStore { store in
            try await store.readMessage(identifier) { file in
                try Envelope.Content(emlx: file.data, expectedMessageID: file.message.messageID)
            }
        }
    }

    /// A message reference resolved to the Envelope identifier the store reads by.
    private struct ResolvedMessage {
        let identifier: Envelope.Message.Identifier
        /// How many rows a mid: or gid: reference named, when it named more than the one described.
        let matches: Int?
    }

    /// The engine's common list arguments for the Tier B list tools.
    ///
    /// Sorting by sent or display is allowed here, unlike `mail_messages_search`:
    /// the direct index reader can refuse precisely when the column is absent
    /// instead of refusing the argument outright.
    private struct TierBListOptions {
        let account: String?
        let mailbox: String?
        let allMailboxes: Bool
        let unreadOnly: Bool
        let threads: Bool
        let since: Date?
        let limit: Int
        let offset: Int
        let fields: MailSearchFields
        let sort: MailIndexSort
    }

    private func tierBListOptions(in arguments: [String: Value]) throws -> TierBListOptions {
        let allMailboxes =
            try argument("allMailboxes", in: arguments, as: \.boolValue)
            ?? argument("all_mailboxes", in: arguments, as: \.boolValue) ?? false
        let sortRaw = try argument("sort", in: arguments, as: \.stringValue) ?? MailIndexSort.received.rawValue
        guard let sort = MailIndexSort(rawValue: sortRaw) else {
            throw MailError.invalidArgument("sort must be received, sent, or display")
        }
        let fieldsRaw = try argument("fields", in: arguments, as: \.stringValue) ?? "standard"
        guard let fields = MailSearchFields(rawValue: fieldsRaw) else {
            throw MailError.invalidArgument("fields must be minimal, standard, or full")
        }
        let limit = try argument("limit", in: arguments, as: \.intValue) ?? 50
        guard (1 ... maximumToolLimit).contains(limit) else {
            throw MailError.invalidArgument("limit must be 1 through 500")
        }
        let offset = try argument("offset", in: arguments, as: \.intValue) ?? 0
        guard (0 ... maximumOffset).contains(offset) else {
            throw MailError.invalidArgument("offset must be 0 through 100000")
        }
        return TierBListOptions(
            account: try argument("account", in: arguments, as: \.stringValue),
            mailbox: try argument("mailbox", in: arguments, as: \.stringValue),
            allMailboxes: allMailboxes,
            unreadOnly: try argument("unread", in: arguments, as: \.boolValue) ?? false,
            threads: try argument("threads", in: arguments, as: \.boolValue) ?? false,
            since: try sinceDate(in: arguments),
            limit: limit,
            offset: offset,
            fields: fields,
            sort: sort
        )
    }

    /// The `since` argument as a received-date lower bound, as `listOptions` reads it.
    private func sinceDate(in arguments: [String: Value]) throws -> Date? {
        guard let raw = try argument("since", in: arguments, as: \.stringValue) else { return nil }
        guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: raw) else {
            throw MailError.invalidArgument("since must be YYYY-MM-DD or an ISO 8601 date")
        }
        return Calendar.current.normalizedStartDate(from: parsed.date, isDateOnly: parsed.isDateOnly)
    }

    /// Resolves account and mailbox tokens to mailbox row identifiers over the
    /// Envelope mailbox list, and says whether the scope is only trash mailboxes
    /// (the one scope a list keeps deleted rows for, as the engine does).
    private func scopeMailboxRowIDs(account: String?, mailbox: String?) async throws -> (
        rowIDs: [Int64]?, trashOnly: Bool
    ) {
        guard account != nil || mailbox != nil else { return (nil, false) }
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let resolution = try MailSearchScope.resolve(
            account: account,
            mailbox: mailbox,
            mailboxes: mailboxes.map {
                MailSearchScope.Row(
                    idDescription: $0.id.description,
                    rowID: $0.id.rowID,
                    name: $0.name,
                    url: $0.url,
                    role: $0.role,
                    accountID: $0.account?.id,
                    accountEmail: $0.account?.email
                )
            }
        )
        var trashOnly = false
        if let rowIDs = resolution.mailboxRowIDs, !rowIDs.isEmpty {
            let roleByRowID = Dictionary(
                mailboxes.map { ($0.id.rowID, $0.role) },
                uniquingKeysWith: { first, _ in first }
            )
            trashOnly = rowIDs.allSatisfy { roleByRowID[$0] == .trash }
        }
        return (resolution.mailboxRowIDs.map { $0.sorted() }, trashOnly)
    }

    /// The flag colour argument as its index code, by name or number, as the
    /// engine's flagged command reads `--color`.
    private func flagColorCode(in arguments: [String: Value]) throws -> Int64? {
        guard let raw = try argument("color", in: arguments, as: \.stringValue) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !text.isEmpty, text.allSatisfy(\.isNumber) {
            guard let code = Int64(text) else {
                throw MailError.invalidArgument("unknown flag color: \(raw)")
            }
            return code
        }
        guard let code = MailFlagColor.code(forName: text) else {
            throw MailError.invalidArgument(
                "unknown flag color: \(raw). Use red, orange, yellow, green, blue, purple, gray, or 1-7"
            )
        }
        return code
    }

    /// Runs one direct-index list (flagged, urgent, follow-up, inbox
    /// categories, drafts, query matches) with the engine's common list
    /// arguments: scope, unread, since, sort, fields, threads paging by
    /// conversation, and an exact matching count. `additional` is one
    /// extra AND clause (a category view, the drafts predicate, a
    /// compiled query); `scopeOverride` replaces the token-resolved scope
    /// for the inbox-category scoping the engine applies.
    private func indexList(
        arguments: [String: Value],
        predicate: MailIndexListPredicate? = nil,
        additional: (String, [MailIndexBinding])? = nil,
        unavailable: [String: String] = [:],
        scopeOverride: MailIndexScope? = nil,
        decorateRow: ((MailIndexMessageRow, inout [String: Value]) -> Void)? = nil
    ) async throws -> Value {
        let options = try tierBListOptions(in: arguments)
        let scope: MailIndexScope
        if let scopeOverride {
            scope = scopeOverride
        } else {
            let scopeResolution = try await scopeMailboxRowIDs(
                account: options.account,
                mailbox: options.mailbox
            )
            scope = MailIndexScope(
                mailboxRowIDs: scopeResolution.rowIDs,
                unreadOnly: options.unreadOnly,
                since: options.since,
                excludeDeleted: !scopeResolution.trashOnly
            )
        }
        return try withMailIndex { reader, _ -> Value in
            var unavailable = unavailable
            if let predicate {
                try reader.requireListSupport(predicate: predicate, sort: options.sort)
            }
            func finish(_ items: [Value], count: Int) -> Value {
                var result: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "itemListElement": .array(items),
                    "count": .int(count),
                    "offset": .int(options.offset),
                    "limit": .int(options.limit),
                ]
                if !unavailable.isEmpty {
                    result["unavailable"] = .object(unavailable.mapValues(Value.string))
                }
                return .object(result)
            }
            if options.threads {
                let conversations = try reader.conversationPage(
                    predicate: predicate,
                    scope: scope,
                    sort: options.sort,
                    limit: options.limit,
                    offset: options.offset,
                    additional: additional
                )
                let (rows, threadsTruncated) = try reader.rowsInConversations(
                    conversations,
                    predicate: predicate,
                    scope: scope,
                    sort: options.sort,
                    additional: additional
                )
                if threadsTruncated {
                    unavailable["threads"] =
                        "This page's conversations hold over \(MailIndexReader.maximumThreadRows) messages in all, so some thread messages are not shown here."
                }
                let threads = MailThreads.threadValues(conversations: conversations, rows: rows)
                let count = try reader.conversationCount(
                    predicate: predicate,
                    scope: scope,
                    additional: additional
                )
                return finish(threads, count: count)
            }
            let rows = try reader.listRows(
                predicate: predicate,
                scope: scope,
                sort: options.sort,
                limit: options.limit,
                offset: options.offset,
                additional: additional
            )
            let count = try reader.listCount(predicate: predicate, scope: scope, additional: additional)
            let items: [Value] = rows.map { row in
                var object = row.value(forFields: options.fields).objectValue ?? [:]
                // The engine's urgent, follow-up, high-impact and send-later
                // lists add these two decorations to every row; its flagged
                // list does not, so neither is added here.
                let decoratesIntelligence = predicate.map(\.decoratesIntelligenceRows) ?? false
                if decoratesIntelligence {
                    if let reason = MailCategories.primaryReason(
                        modelCategory: row.modelCategory,
                        isUrgent: row.isUrgent
                    ) {
                        object["primaryReason"] = .string(reason)
                    }
                    if let followUp = MailFollowUp.value(start: row.followUpStart, end: row.followUpEnd) {
                        object["followUp"] = followUp
                    }
                }
                decorateRow?(row, &object)
                return .object(object)
            }
            return finish(items, count: count)
        }
    }

    /// The engine's common list properties, shared by the inbox and drafts
    /// lists (catalog `_list_schema`).
    private func inboxListProperties(includeCategory: Bool = true) -> OrderedDictionary<String, JSONSchema> {
        var properties: OrderedDictionary<String, JSONSchema> = [
            "account": .string(
                description: "Only this account: its @id, email, or name (name needs the Accounts grant)"
            ),
            "mailbox": .string(
                description: "Matching mailboxes: an @id from mail_mailboxes_list, a role, a name, or a url substring"
            ),
            "all_mailboxes": .boolean(description: "Search every mailbox, not just the role-scoped ones"),
            "allMailboxes": .boolean(description: "Search every mailbox, not just the role-scoped ones"),
            "unread": .boolean(description: "Only unread messages"),
            "threads": .boolean(description: "Group by conversation_id, paging by conversation"),
            "since": .string(description: "Received at or after this day (YYYY-MM-DD, local) or ISO 8601 date"),
            "limit": .integer(
                description: "Maximum rows to return (1 to 500, default 50)",
                default: .int(50),
                minimum: 1,
                maximum: maximumToolLimit
            ),
            "offset": .integer(
                description: "Skip the first N matching rows (0 to 100000)",
                default: .int(0),
                minimum: 0,
                maximum: maximumOffset
            ),
            "sort": .string(
                description:
                    "received (default), sent, or display. sent and display refuse when the index does not record those dates.",
                enum: ["received", "sent", "display"]
            ),
            "fields": .string(
                description: "Row detail: minimal, standard (default), or full",
                enum: ["minimal", "standard", "full"]
            ),
        ]
        if includeCategory {
            properties["category"] = .string(
                description:
                    "Inbox category: primary, transactions, updates, promotions, uncategorized, or all (default)",
                enum: ["primary", "transactions", "updates", "promotions", "uncategorized", "all"]
            )
        }
        return properties
    }

    /// The account a mailbox belongs to: Envelope's account when it records
    /// one, else the identifier its URL names (a file mailbox's account
    /// folder), so file mailboxes scope and resolve like any other.
    private func effectiveAccountID(of mailbox: Envelope.Mailbox) -> String? {
        mailbox.account?.id ?? MailAccountsDirectory.accountID(ofURL: mailbox.url)
    }

    /// The mailboxes behind one account token, as the engine's
    /// `mailboxes --account` resolves it (`match_account`): with the
    /// Accounts grant, the directory's records answer first (exact UUID,
    /// name, or address, then partial, ties toward a real mail store), so
    /// a name or alias address the Envelope index never recorded still
    /// resolves and an exact directory match beats an Envelope substring.
    /// Without a directory match the Envelope-derived @id/email tiers
    /// answer, refusing unknown or ambiguous tokens as the search does.
    private func accountScopedMailboxes(
        token: String,
        mailboxes: [Envelope.Mailbox],
        roles: [Int64: (role: MailMailboxRole?, source: String)],
        directory: MailAccountDirectory?
    ) throws -> [Envelope.Mailbox] {
        if let directory, let account = directory.firstMatch(token: token) {
            return mailboxes.filter { effectiveAccountID(of: $0)?.lowercased() == account.id.lowercased() }
        }
        let resolution = try MailSearchScope.resolve(
            account: token,
            mailbox: nil,
            mailboxes: searchScopeRows(mailboxes: mailboxes, roles: roles)
        )
        if let accountID = resolution.accountID {
            return mailboxes.filter { effectiveAccountID(of: $0)?.lowercased() == accountID.lowercased() }
        }
        return mailboxes
    }

    /// Scope rows for token resolution, with roles upgraded by the account
    /// directory when it is available.
    private func searchScopeRows(
        mailboxes: [Envelope.Mailbox],
        roles: [Int64: (role: MailMailboxRole?, source: String)]
    ) -> [MailSearchScope.Row] {
        mailboxes.map { mailbox in
            MailSearchScope.Row(
                idDescription: mailbox.id.description,
                rowID: mailbox.id.rowID,
                name: mailbox.name,
                url: mailbox.url,
                role: roles[mailbox.id.rowID]?.role ?? mailbox.role,
                accountID: effectiveAccountID(of: mailbox),
                accountEmail: mailbox.account?.email
            )
        }
    }

    /// Account and mailbox tokens resolved to mailbox row identifiers, with
    /// the directory name fallback. Returns nil row identifiers when neither
    /// token scopes the list.
    private func resolveListScope(
        account: String?,
        mailbox: String?,
        mailboxes: [Envelope.Mailbox],
        roles: [Int64: (role: MailMailboxRole?, source: String)],
        directory: MailAccountDirectory?
    ) throws -> (accountID: String?, mailboxRowIDs: [Int64]?) {
        do {
            let resolution = try MailSearchScope.resolve(
                account: account,
                mailbox: mailbox,
                mailboxes: searchScopeRows(mailboxes: mailboxes, roles: roles)
            )
            return (resolution.accountID, resolution.mailboxRowIDs.map { Array($0) })
        } catch {
            guard let account, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let directory, let matched = directory.firstMatch(token: account)
            else { throw error }
            let scoped = mailboxes.filter { $0.account?.id.lowercased() == matched.id.lowercased() }
            if let mailbox, !mailbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let resolution = try MailSearchScope.resolve(
                    account: nil,
                    mailbox: mailbox,
                    mailboxes: searchScopeRows(mailboxes: scoped, roles: roles)
                )
                return (matched.id, resolution.mailboxRowIDs.map { Array($0) })
            }
            return (matched.id, scoped.map(\.id.rowID))
        }
    }

    /// The mailbox roles after account correction: an account's own
    /// special-mailbox settings (Accounts grant) win over the name
    /// heuristic, and the source says which answered. `displayNames`
    /// carries the tree mode's Info.plist MailboxName overrides, which
    /// the engine substitutes for the URL name before resolving roles.
    private func resolvedMailboxRoles(
        mailboxes: [Envelope.Mailbox],
        directory: MailAccountDirectory?,
        displayNames: [Int64: String] = [:]
    ) -> [Int64: (role: MailMailboxRole?, source: String)] {
        var resolved: [Int64: (role: MailMailboxRole?, source: String)] = [:]
        for mailbox in mailboxes {
            var role = mailbox.role
            var source = "heuristic"
            let path = MailAccountsDirectory.path(ofURL: mailbox.url)
            let displayName = displayNames[mailbox.id.rowID]
            if let directory, let accountID = effectiveAccountID(of: mailbox),
                let account = directory.account(id: accountID)
            {
                let name = displayName ?? path.split(separator: "/").last.map(String.init) ?? mailbox.name
                if let mapped = account.role(forPath: path, name: name) {
                    role = mapped
                    source = account.roleSource
                } else if let displayName {
                    role = MailAccountsDirectory.heuristicRole(path: path, name: displayName)
                }
            } else if let displayName {
                role = MailAccountsDirectory.heuristicRole(path: path, name: displayName)
            }
            resolved[mailbox.id.rowID] = (role, source)
        }
        return resolved
    }

    /// Loads the Accounts4 account directory inside the Accounts grant, or
    /// says why it cannot. A missing grant is the ordinary case until the
    /// person grants the folder in Settings; callers degrade to the
    /// Envelope-derived answers and name the gap.
    private func accountDirectory(
        mailboxes: [Envelope.Mailbox]
    ) -> (directory: MailAccountDirectory?, unavailable: String?) {
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)
            let versionURL = try withSecurityScopedAccess(root) { root in
                if isStale {
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                return try store(for: root).location().versionURL
            }
            let descriptors = mailboxes.map {
                MailMailboxDescriptor(accountID: $0.account?.id, url: $0.url, name: $0.name, role: $0.role)
            }
            let loaded = try accountsGrant.withAccess { folder in
                MailAccountsDirectory.load(
                    dbURL: folder.appendingPathComponent("Accounts4.sqlite"),
                    mailboxDescriptors: descriptors,
                    mailRoot: versionURL
                )
            }
            return (MailAccountDirectory(accounts: loaded.accounts, warnings: loaded.warnings), nil)
        } catch let failure as MailAccountsGrant.Failure {
            return (nil, failure.errorDescription)
        } catch {
            return (
                nil,
                "The Accounts folder grant could not be used (\(error.localizedDescription)), so account names, types and special-mailbox settings in ~/Library/Accounts/Accounts4.sqlite are not read."
            )
        }
    }

    /// `mail_mailboxes_list`: account filter, tree nesting, stored counts,
    /// and account-corrected roles.
    private func mailboxesList(in arguments: [String: Value]) async throws -> Value {
        let accountToken = try argument("account", in: arguments, as: \.stringValue)
        let tree = try argument("tree", in: arguments, as: \.boolValue) ?? false
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, directoryUnavailable) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        var scoped = mailboxes
        if let accountToken, !accountToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scoped = try accountScopedMailboxes(
                token: accountToken,
                mailboxes: mailboxes,
                roles: roles,
                directory: directory
            )
        }
        // Per-mailbox counts Mail maintains in the index itself, and the
        // store directory the Info.plist lookup needs. The engine reads
        // those stored columns verbatim (deleted and label membership
        // included), so the counts here are the same pass-through; a
        // reader failure answers null counts and names the gap rather
        // than failing the listing.
        let indexInfo: (counts: [Int64: MailboxStoredCounts], versionURL: URL)? =
            try? withMailIndex { reader, _ in
                (counts: try reader.mailboxStoredCounts(), versionURL: reader.versionURL)
            }
        let unrecordedCounts = MailboxStoredCounts(total: nil, unread: nil, deleted: nil, unseen: nil).value
        // Tree mode only (the engine's `include_info`): each mailbox's
        // Info.plist record, whose MailboxName replaces the URL name for
        // the row, the tree node, and role resolution.
        var infoByRowID: [Int64: [String: Value]] = [:]
        if tree, let versionURL = indexInfo?.versionURL {
            for mailbox in scoped {
                if let url = mailbox.url,
                    let info = mailboxInfoValue(versionURL: versionURL, mailboxURL: url)
                {
                    infoByRowID[mailbox.id.rowID] = info
                }
            }
        }
        let displayNames = Dictionary(
            infoByRowID.compactMap { rowID, info in info["MailboxName"]?.stringValue.map { (rowID, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let effectiveRoles =
            displayNames.isEmpty
            ? roles
            : resolvedMailboxRoles(mailboxes: scoped, directory: directory, displayNames: displayNames)
        func mailboxObject(_ mailbox: Envelope.Mailbox) -> [String: Value] {
            var object = mailbox.value.objectValue ?? [:]
            // The bare row the engine calls `id`, beside the native @id,
            // and the account UUID string beside the native account object.
            object["id"] = .int(Int(mailbox.id.rowID))
            if let accountID = mailbox.account?.id ?? MailAccountsDirectory.accountID(ofURL: mailbox.url) {
                object["accountID"] = .string(accountID)
            }
            let path = MailAccountsDirectory.path(ofURL: mailbox.url)
            object["path"] = .string(path)
            // A file mailbox's Envelope name is its `.mbox` folder name; the
            // derived in-account path above already strips that suffix.
            let isFileURL = mailbox.url.flatMap(URL.init(string:))?.isFileURL ?? false
            if let displayName = displayNames[mailbox.id.rowID] {
                object["name"] = .string(displayName)
            } else if isFileURL, let lastSegment = path.split(separator: "/").last {
                object["name"] = .string(String(lastSegment))
            } else if object["name"] == nil || object["name"] == .null,
                let lastSegment = path.split(separator: "/").last
            {
                object["name"] = .string(String(lastSegment))
            }
            if let resolved = effectiveRoles[mailbox.id.rowID] {
                object["role"] = resolved.role.map { Value.string($0.rawValue) } ?? .null
                object["roleSource"] = .string(resolved.source)
            }
            object["counts"] = indexInfo?.counts[mailbox.id.rowID]?.value ?? unrecordedCounts
            if let info = infoByRowID[mailbox.id.rowID] {
                object["info"] = .object(info)
            }
            return object
        }
        var unavailable: [String: String] = [:]
        if directory == nil, let directoryUnavailable {
            unavailable["accountsDatabase"] = directoryUnavailable
        } else if directory?.warnings.contains("accounts_unreadable") == true {
            unavailable["accountsDatabase"] =
                "Accounts4.sqlite inside the granted Accounts folder could not be read, so the accounts behind these mailboxes are the stubs the discovered account identifiers name (no names, addresses, or special-mailbox settings) and every roleSource is heuristic."
        }
        if indexInfo == nil {
            unavailable["counts"] =
                "The Envelope Index per-mailbox counts (total, unread, deleted, unseen) could not be read, so counts are null rather than the values Mail maintains on the mailboxes table."
        }
        let warnings = directory?.warnings ?? []
        if tree {
            let objectsByRowID = Dictionary(
                scoped.map { ($0.id.rowID, mailboxObject($0)) },
                uniquingKeysWith: { first, _ in first }
            )
            let roots = mailboxTreeRoots(
                mailboxes: scoped,
                objectsByRowID: objectsByRowID,
                displayNames: displayNames
            )
            var result: [String: Value] = [
                "count": .int(scoped.count),
                "tree": .array(roots),
            ]
            if !warnings.isEmpty {
                result["warnings"] = .array(warnings.map(Value.string))
            }
            if !unavailable.isEmpty {
                result["unavailable"] = .object(unavailable.mapValues(Value.string))
            }
            return .object(result)
        }
        // Flat rows in mailbox row order, the order the engine's table
        // scan returns them; Envelope's own listing order is not kept.
        let ordered = scoped.sorted { $0.id.rowID < $1.id.rowID }
        var result: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "count": .int(ordered.count),
            "itemListElement": .array(ordered.map { Value.object(mailboxObject($0)) }),
        ]
        if !warnings.isEmpty {
            result["warnings"] = .array(warnings.map(Value.string))
        }
        if !unavailable.isEmpty {
            result["unavailable"] = .object(unavailable.mapValues(Value.string))
        }
        log.debug("Successfully listed \(scoped.count) mailboxes")
        return .object(result)
    }

    /// The engine's mailbox tree (`mailbox_tree`, engine/accounts.py):
    /// nodes per (account, path), parents created on the way down, taken
    /// from the mailboxes' URL paths.
    private func mailboxTreeRoots(
        mailboxes: [Envelope.Mailbox],
        objectsByRowID: [Int64: [String: Value]],
        displayNames: [Int64: String]
    ) -> [Value] {
        final class Node {
            let account: String
            let path: String
            var name: String
            var mailbox: [String: Value]?
            var children: [Node] = []
            init(account: String, path: String, name: String) {
                self.account = account
                self.path = path
                self.name = name
            }
        }
        var nodes: [String: Node] = [:]
        var roots: [Node] = []
        func ensure(_ account: String, _ path: String) -> Node {
            let key = "\(account)\u{1F}\(path)"
            if let existing = nodes[key] { return existing }
            let fallback = path.split(separator: "/").last.map(String.init) ?? (path.isEmpty ? account : path)
            let node = Node(account: account, path: path, name: fallback)
            nodes[key] = node
            if path.isEmpty {
                roots.append(node)
            } else {
                let parentPath = path.split(separator: "/", omittingEmptySubsequences: false)
                    .dropLast().joined(separator: "/")
                ensure(account, parentPath).children.append(node)
            }
            return node
        }
        func accountOf(_ mailbox: Envelope.Mailbox) -> String {
            effectiveAccountID(of: mailbox) ?? ""
        }
        let sorted = mailboxes.sorted {
            (accountOf($0), MailAccountsDirectory.path(ofURL: $0.url))
                < (accountOf($1), MailAccountsDirectory.path(ofURL: $1.url))
        }
        for mailbox in sorted {
            let account = accountOf(mailbox)
            let path = MailAccountsDirectory.path(ofURL: mailbox.url)
            let node = ensure(account, path)
            if let name = displayNames[mailbox.id.rowID]
                ?? path.split(separator: "/").last.map(String.init) ?? mailbox.name
            {
                node.name = name
            }
            if let object = objectsByRowID[mailbox.id.rowID] {
                node.mailbox = object
            }
        }
        func value(_ node: Node) -> Value {
            .object([
                "account": .string(node.account),
                "path": .string(node.path),
                "name": .string(node.name),
                "mailbox": node.mailbox.map(Value.object) ?? .null,
                "children": .array(node.children.map(value)),
            ])
        }
        return roots.map(value)
    }

    /// One mailbox's Info.plist record (MailboxID, MailboxName), as the
    /// engine's tree rows carry it.
    private func mailboxInfoValue(versionURL: URL, mailboxURL: String) -> [String: Value]? {
        let url = MailLocator.mboxPath(versionURL: versionURL, mailboxURL: mailboxURL)
            .appendingPathComponent("Info.plist")
        guard let plist = readPlist(at: url) as? [String: Any] else { return nil }
        var out: [String: Value] = [:]
        for key in ["MailboxID", "MailboxName"] {
            if let value = plist[key] {
                out[key] = MailPlists.value(from: value)
            }
        }
        return out.isEmpty ? nil : out
    }

    /// `mail_accounts_list`: Accounts4 records behind the Accounts grant,
    /// Envelope-derived accounts without it.
    private func accountsList() async throws -> Value {
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, directoryUnavailable) = accountDirectory(mailboxes: mailboxes)
        guard let directory else {
            let accounts = MailAccountList.list(
                from: mailboxes.map {
                    MailAccountList.Row(
                        accountID: $0.account?.id,
                        email: $0.account?.email,
                        mailboxID: $0.id.description
                    )
                }
            )
            log.debug("Successfully listed \(accounts.count) accounts")
            var result: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(accounts.map(\.value)),
            ]
            if let directoryUnavailable {
                result["unavailable"] = .object(["accountsDatabase": .string(directoryUnavailable)])
            }
            return .object(result)
        }
        let items: [Value] = directory.accounts.map { account in
            var object = account.value.objectValue ?? [:]
            let owned = mailboxes.filter { $0.account?.id.lowercased() == account.id.lowercased() }
            if object["email"] == nil || object["email"] == .null,
                let email = account.addresses.first ?? owned.first?.account?.email
            {
                object["email"] = .string(email)
            }
            object["mailboxCount"] = .int(owned.count)
            object["mailboxes"] = .array(owned.map { Value.string($0.id.description) })
            return .object(object)
        }
        log.debug("Successfully listed \(items.count) accounts")
        var result: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(items),
            "count": .int(items.count),
        ]
        if directory.warnings.contains("accounts_unreadable") {
            result["unavailable"] = .object([
                "accountsDatabase": .string(
                    "Accounts4.sqlite inside the granted Accounts folder could not be read, so the accounts below are the stubs the discovered account identifiers name (type unknown, no addresses or special-mailbox settings)."
                )
            ])
        }
        if !directory.warnings.isEmpty {
            result["warnings"] = .array(directory.warnings.map(Value.string))
        }
        return .object(result)
    }

    /// The inbox-scoped mailbox rows for a category list, as the engine's
    /// `_resolve_scope` and the native category counts scope them: a
    /// mailbox token wins, then all_mailboxes within the account, else the
    /// account's (or every account's) inbox mailboxes.
    private func inboxScopedRowIDs(
        account: String?,
        mailbox: String?,
        allMailboxes: Bool,
        mailboxes: [Envelope.Mailbox],
        roles: [Int64: (role: MailMailboxRole?, source: String)],
        directory: MailAccountDirectory?
    ) throws -> [Int64]? {
        if mailbox != nil {
            let resolution = try resolveListScope(
                account: account,
                mailbox: mailbox,
                mailboxes: mailboxes,
                roles: roles,
                directory: directory
            )
            return resolution.mailboxRowIDs?.sorted()
        }
        if account != nil {
            let resolution = try resolveListScope(
                account: account,
                mailbox: nil,
                mailboxes: mailboxes,
                roles: roles,
                directory: directory
            )
            guard let accountRowIDs = resolution.mailboxRowIDs else { return nil }
            if allMailboxes { return accountRowIDs.sorted() }
            return
                mailboxes
                .filter { accountRowIDs.contains($0.id.rowID) && roles[$0.id.rowID]?.role == .inbox }
                .map(\.id.rowID)
                .sorted()
        }
        if allMailboxes { return nil }
        return mailboxes.filter { roles[$0.id.rowID]?.role == .inbox }.map(\.id.rowID).sorted()
    }

    /// `mail_inbox`: one inbox category view from the index.
    private func inboxList(in arguments: [String: Value]) async throws -> Value {
        let categoryRaw = try argument("category", in: arguments, as: \.stringValue) ?? "all"
        guard let category = MailInboxCategory(rawValue: categoryRaw) else {
            throw MailError.invalidArgument(
                "category must be primary, transactions, updates, promotions, uncategorized, or all"
            )
        }
        let account = try argument("account", in: arguments, as: \.stringValue)
        let mailbox = try argument("mailbox", in: arguments, as: \.stringValue)
        let allMailboxes =
            try argument("allMailboxes", in: arguments, as: \.boolValue)
            ?? argument("all_mailboxes", in: arguments, as: \.boolValue) ?? false
        let unreadOnly = try argument("unread", in: arguments, as: \.boolValue) ?? false
        let since = try sinceDate(in: arguments)

        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, _) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        let rowIDs = try inboxScopedRowIDs(
            account: account,
            mailbox: mailbox,
            allMailboxes: allMailboxes,
            mailboxes: mailboxes,
            roles: roles,
            directory: directory
        )
        let scope = MailIndexScope(
            mailboxRowIDs: rowIDs,
            unreadOnly: unreadOnly,
            since: since,
            excludeDeleted: true
        )
        let schema = try withMailIndex { reader, _ in reader.schema }
        let clause = try MailIndexQuery.categoryViewClause(schema: schema, category: category)
        var unavailable: [String: String] = [:]
        if let note = clause.unavailable {
            unavailable["category"] = note
        }
        return try await indexList(
            arguments: arguments,
            predicate: nil,
            additional: (clause.sql, clause.bindings),
            unavailable: unavailable,
            scopeOverride: scope,
            decorateRow: { row, object in
                if category == .primary || category == .all,
                    let reason = MailCategories.primaryReason(
                        modelCategory: row.modelCategory,
                        isUrgent: row.isUrgent
                    )
                {
                    object["primaryReason"] = .string(reason)
                }
                if let followUp = MailFollowUp.value(start: row.followUpStart, end: row.followUpEnd) {
                    object["followUp"] = followUp
                }
            }
        )
    }

    /// `mail_drafts`: drafts-role mailboxes plus draft-flagged rows anywhere.
    private func draftsList(in arguments: [String: Value]) async throws -> Value {
        let account = try argument("account", in: arguments, as: \.stringValue)
        let mailbox = try argument("mailbox", in: arguments, as: \.stringValue)
        let unreadOnly = try argument("unread", in: arguments, as: \.boolValue) ?? false
        let since = try sinceDate(in: arguments)

        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, _) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        let draftRowIDs = mailboxes.filter { roles[$0.id.rowID]?.role == .drafts }.map(\.id.rowID).sorted()
        let resolution = try resolveListScope(
            account: account,
            mailbox: mailbox,
            mailboxes: mailboxes,
            roles: roles,
            directory: directory
        )
        let rowIDs = resolution.mailboxRowIDs?.sorted()
        let trashOnly =
            rowIDs.map { ids in
                !ids.isEmpty && ids.allSatisfy { roles[$0]?.role == .trash }
            } ?? false
        let scope = MailIndexScope(
            mailboxRowIDs: rowIDs,
            unreadOnly: unreadOnly,
            since: since,
            excludeDeleted: !trashOnly
        )
        let schema = try withMailIndex { reader, _ in reader.schema }
        let clause = MailIndexQuery.draftsClause(schema: schema, draftMailboxIDs: draftRowIDs)
        var unavailable: [String: String] = [:]
        if let note = clause.unavailable {
            unavailable["draftFlag"] = note
        }
        return try await indexList(
            arguments: arguments,
            predicate: nil,
            additional: (clause.sql, clause.bindings),
            unavailable: unavailable,
            scopeOverride: scope
        )
    }

    /// `mail_messages_in_mailbox`: one mailbox's messages, with the common
    /// list arguments over the named mailbox.
    private func inMailboxList(in arguments: [String: Value]) async throws -> Value {
        guard let mailboxToken = try argument("mailbox", in: arguments, as: \.stringValue),
            !mailboxToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw MailError.invalidArgument("mailbox is required: name the mailbox to list")
        }
        let account = try argument("account", in: arguments, as: \.stringValue)
        let unreadOnly = try argument("unread", in: arguments, as: \.boolValue) ?? false
        let since = try sinceDate(in: arguments)

        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, _) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        let resolution = try resolveListScope(
            account: account,
            mailbox: mailboxToken,
            mailboxes: mailboxes,
            roles: roles,
            directory: directory
        )
        let rowIDs = resolution.mailboxRowIDs?.sorted()
        let trashOnly =
            rowIDs.map { ids in
                !ids.isEmpty && ids.allSatisfy { roles[$0]?.role == .trash }
            } ?? false
        let scope = MailIndexScope(
            mailboxRowIDs: rowIDs,
            unreadOnly: unreadOnly,
            since: since,
            excludeDeleted: !trashOnly
        )
        return try await indexList(
            arguments: arguments,
            predicate: nil,
            scopeOverride: scope
        )
    }

    /// Mail's own preferences plist, when this process may read it: the
    /// container copy first, then the shared Preferences copy, as the
    /// engine reads them. Unreadable preferences lose flag names only.
    private func mailPreferencesPlist() -> Any? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for url in [
            home.appendingPathComponent(
                "Library/Containers/com.apple.mail/Data/Library/Preferences/com.apple.mail.plist"
            ),
            home.appendingPathComponent("Library/Preferences/com.apple.mail.plist"),
        ] {
            if let plist = readPlist(at: url) {
                return plist
            }
        }
        return nil
    }

    /// `mail_messages_search` with a Boolean `query`: the compiled query
    /// over index columns, the common list arguments applied as scope,
    /// threads grouping by conversation, and the bounded body scan when
    /// `body` is set and the query carries words.
    private func querySearch(query: String, in arguments: [String: Value]) async throws -> Value {
        for name in ["sender", "subject", "start", "end"] {
            if try argument(name, in: arguments, as: \.stringValue) != nil {
                throw MailError.invalidArgument(
                    "\(name) cannot be combined with query: the Boolean query language replaces the Envelope filters. Drop \(name) or drop query."
                )
            }
        }
        if try argument("isRead", in: arguments, as: \.boolValue) != nil {
            throw MailError.invalidArgument(
                "isRead cannot be combined with query: use is:read or is:unread in the query. Drop isRead or drop query."
            )
        }
        if try argument("cursor", in: arguments, as: \.stringValue) != nil {
            throw MailError.invalidArgument(
                "cursor belongs to the Envelope search; a query search pages with offset. Drop cursor and pass offset instead."
            )
        }
        let bodyFlag = try argument("body", in: arguments, as: \.boolValue) ?? false
        let options = try tierBListOptions(in: arguments)
        let view = try mailView(in: arguments)

        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, _) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        let resolution = try resolveListScope(
            account: options.account,
            mailbox: options.mailbox,
            mailboxes: mailboxes,
            roles: roles,
            directory: directory
        )
        var rowIDs = resolution.mailboxRowIDs
        if let role = view.role, !options.allMailboxes {
            let roleIDs = Set(mailboxes.filter { roles[$0.id.rowID]?.role == role }.map(\.id.rowID))
            rowIDs = rowIDs.map { Array(Set($0).intersection(roleIDs)) } ?? Array(roleIDs)
        }
        let trashOnly =
            rowIDs.map { ids in
                !ids.isEmpty && ids.allSatisfy { roles[$0]?.role == .trash }
            } ?? false
        let scope = MailIndexScope(
            mailboxRowIDs: rowIDs?.sorted(),
            unreadOnly: options.unreadOnly || view == .unread,
            since: options.since,
            excludeDeleted: !trashOnly
        )
        let vipPlist = try? withMailData { mailData in
            readPlist(at: mailData.appendingPathComponent(MailPlists.vipsName))
        }
        let vipAddresses = vipPlist.flatMap { MailPlists.vipAddresses(in: $0) }
        let junkRowIDs = mailboxes.filter { roles[$0.id.rowID]?.role == .junk }.map(\.id.rowID)
        let draftRowIDs = mailboxes.filter { roles[$0.id.rowID]?.role == .drafts }.map(\.id.rowID)
        let mailboxResolver: (String) throws -> [Int64] = { token in
            ((try? self.resolveListScope(
                account: nil,
                mailbox: token,
                mailboxes: mailboxes,
                roles: roles,
                directory: directory
            ))?.mailboxRowIDs) ?? []
        }
        let accountResolver: (String) throws -> [Int64] = { token in
            if let resolved = try? self.resolveListScope(
                account: token,
                mailbox: nil,
                mailboxes: mailboxes,
                roles: roles,
                directory: directory
            ), let ids = resolved.mailboxRowIDs {
                return ids
            }
            if let directory, let account = directory.firstMatch(token: token) {
                return
                    mailboxes
                    .filter { $0.account?.id.lowercased() == account.id.lowercased() }
                    .map(\.id.rowID)
            }
            throw MailError.invalidArgument(
                "unknown account: \(token). Use an account @id, email, or name from mail_accounts_list."
            )
        }

        return try await withMailIndex { reader, store -> Value in
            let context = MailQueryContext(
                schema: reader.schema,
                resolveMailbox: mailboxResolver,
                resolveAccount: accountResolver,
                resolveLabel: mailboxResolver,
                vipAddresses: vipAddresses,
                junkMailboxIDs: junkRowIDs,
                draftMailboxIDs: draftRowIDs
            )
            let compiled = try MailQuery.compile(query, context: context, body: bodyFlag)
            var unavailable: [String: String] = [:]
            for warning in compiled.warnings where warning.hasPrefix("predicate_disabled:") {
                let name = String(warning.dropFirst("predicate_disabled:".count))
                unavailable[name] =
                    "Query predicate \(name) was not applied because this store's Envelope Index lacks the column or table it needs; results may include messages that predicate would have excluded."
            }
            var additional: (String, [MailIndexBinding]) = (compiled.clause, compiled.bindings)
            var bodyResult: (scanned: Int, truncated: Bool)?
            var snippets: [Int64: String] = [:]
            // Body-scan parity with the engine's `search --body`
            // (engine/commands_reads.py `cmd_search`): the same bounded
            // candidate page (500 in sort order) and the same scan
            // semantics — every free-text word must appear in the body
            // text, no excluded word may. Residual differences, by
            // design: there is no FTS body index to prefer (the engine
            // answers from a current index with token matching and no
            // snippets; this scan reports index "scan" and snippets,
            // like the engine's own scan fallback), and there is no
            // body-limit argument (the engine's --body-limit only ever
            // lowered the same 500 cap). The text scanned is Envelope's
            // decoded body, where the engine walks the MIME parts
            // itself (plain preferred, a blank plain beside HTML
            // falling back to the HTML as text); for plain-text mail
            // the two texts agree.
            if bodyFlag, !compiled.freeText.isEmpty || !compiled.excludedText.isEmpty {
                let candidateLimit = 500
                let candidates = try reader.listRows(
                    predicate: nil,
                    scope: scope,
                    sort: options.sort,
                    limit: candidateLimit + 1,
                    offset: 0,
                    additional: additional
                )
                let truncated = candidates.count > candidateLimit
                let scanned = Array(candidates.prefix(candidateLimit))
                var matched: [Int64] = []
                for row in scanned {
                    // Through the store already open for this search: the
                    // per-candidate `content(of:)` reopened the bookmark,
                    // scope, and store (and re-parsed) up to 500 times.
                    guard let identifier = Envelope.Message.Identifier(row.idText) else { continue }
                    let bodyText: String
                    do {
                        bodyText = try await store.readMessage(identifier) { file in
                            let parts = MailMimeParts.parts(in: file.data)
                            let fallback = try? Envelope.Content(
                                emlx: file.data,
                                expectedMessageID: file.message.messageID
                            )
                            let (decoded, format) = MailMimeParts.bodyText(
                                parts: parts,
                                html: false,
                                fallback: fallback
                            )
                            return format == "html" ? MailHTMLText.text(in: decoded) : decoded
                        }
                    } catch { continue }
                    let haystack = bodyText.lowercased()
                    let included = compiled.freeText.allSatisfy {
                        haystack.contains($0.lowercased())
                    }
                    let excluded = compiled.excludedText.contains {
                        haystack.contains($0.lowercased())
                    }
                    if included, !excluded {
                        matched.append(row.rowID)
                        snippets[row.rowID] = MailSnippet.make(text: bodyText, terms: compiled.freeText)
                    }
                }
                bodyResult = (scanned.count, truncated)
                additional =
                    matched.isEmpty
                    ? ("0 = 1", [])
                    : (
                        "m.ROWID IN (\(matched.map { _ in "?" }.joined(separator: ", ")))",
                        matched.map(MailIndexBinding.integer)
                    )
                if truncated {
                    unavailable["bodyScan"] =
                        "Body search read only the first \(candidateLimit) candidates in sort order; later matches are not included. Narrow the query or filters."
                }
            }
            func finish(_ items: [Value], count: Int) -> Value {
                var result: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "itemListElement": .array(items),
                    "count": .int(count),
                    "offset": .int(options.offset),
                    "limit": .int(options.limit),
                    "query": .string(query),
                    "body": .bool(bodyFlag),
                ]
                if !compiled.warnings.isEmpty {
                    result["warnings"] = .array(compiled.warnings.map(Value.string))
                }
                if !unavailable.isEmpty {
                    result["unavailable"] = .object(unavailable.mapValues(Value.string))
                }
                if let bodyResult {
                    result["bodySearch"] = .object([
                        "scanned": .int(bodyResult.scanned),
                        "limit": .int(500),
                        "truncated": .bool(bodyResult.truncated),
                        "index": .string("scan"),
                    ])
                }
                return .object(result)
            }
            if options.threads {
                let conversations = try reader.conversationPage(
                    predicate: nil,
                    scope: scope,
                    sort: options.sort,
                    limit: options.limit,
                    offset: options.offset,
                    additional: additional
                )
                let (rows, threadsTruncated) = try reader.rowsInConversations(
                    conversations,
                    predicate: nil,
                    scope: scope,
                    sort: options.sort,
                    additional: additional
                )
                if threadsTruncated {
                    unavailable["threads"] =
                        "This page's conversations hold over \(MailIndexReader.maximumThreadRows) messages in all, so some thread messages are not shown here."
                }
                return finish(
                    MailThreads.threadValues(conversations: conversations, rows: rows),
                    count: try reader.conversationCount(predicate: nil, scope: scope, additional: additional)
                )
            }
            let rows = try reader.listRows(
                predicate: nil,
                scope: scope,
                sort: options.sort,
                limit: options.limit,
                offset: options.offset,
                additional: additional
            )
            let items: [Value] = rows.map { row in
                var object = row.value(forFields: options.fields).objectValue ?? [:]
                if let snippet = snippets[row.rowID] {
                    object["snippet"] = .string(snippet)
                }
                return .object(object)
            }
            return finish(items, count: try reader.listCount(predicate: nil, scope: scope, additional: additional))
        }
    }

    /// The raw `.emlx` bytes of one message, as the store reads its file.
    private func emlxData(of identifier: Envelope.Message.Identifier) async throws -> Data {
        try await withStore { store in
            try await store.readMessage(identifier) { file in file.data }
        }
    }

    /// `mail_messages_body`: text, HTML, one part, or the raw message.
    private func messageBody(in arguments: [String: Value]) async throws -> Value {
        let resolved = try await resolvedMessage(in: arguments)
        let identifier = resolved.identifier
        let htmlFlag = try argument("html", in: arguments, as: \.boolValue) ?? false
        let rawFlag = try argument("raw", in: arguments, as: \.boolValue) ?? false
        let partID = try argument("part", in: arguments, as: \.stringValue)
        let maxChars =
            (try argument("maxChars", in: arguments, as: \.intValue)
                ?? argument("max_chars", in: arguments, as: \.intValue)) ?? 20_000
        guard (1 ... 200_000).contains(maxChars) else {
            throw MailError.invalidArgument("maxChars must be 1 through 200000")
        }
        let result = try await withMailIndex { reader, store -> Value in
            guard let row = try reader.row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else {
                throw Envelope.MailError.messageNotFound
            }
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            guard let data = loaded.data else {
                return .object([
                    "@id": .string(identifier.description),
                    "id": .int(Int(identifier.rowID)),
                    "status": .string("partial"),
                    "bodyAvailability": .string("not_downloaded"),
                    "warnings": .array([.string("emlx_missing")]),
                    "unavailable": .object([
                        "body": .string(
                            "Mail has no readable local file for this message, so its body cannot be read; nothing was fetched from the server."
                        )
                    ]),
                ])
            }
            let location = self.emlxLocation(reader: reader, row: row)
            if rawFlag {
                // The cap attachment fetch applies, for the same reason: raw
                // returns whole base64 payloads, and two of them (the RFC 822
                // bytes and the whole .emlx) would otherwise grow without bound.
                let maximumRawBytes = 4 * 1024 * 1024
                if data.count > maximumRawBytes {
                    return .object([
                        "@id": .string(identifier.description),
                        "id": .int(Int(identifier.rowID)),
                        "status": .string("partial"),
                        "bodyAvailability": .string("too_large"),
                        "size": .int(data.count),
                        "maxBytes": .int(maximumRawBytes),
                        "encoding": .string("base64"),
                        "emlx": .object([
                            "path": location.map { Value.string($0.path.path) } ?? .null,
                            "kind": location.map { Value.string($0.kind) } ?? .null,
                        ]),
                        "unavailable": .object([
                            "body": .string(
                                "This message is \(data.count) bytes as stored, over the \(maximumRawBytes)-byte limit for a raw read, so its bytes are not returned. Read mail_messages_body without raw for the text, or mail_messages_attachments for one part."
                            )
                        ]),
                    ])
                }
                let rfc822 = MailMimeParts.rfc822Payload(in: data) ?? data
                var object: [String: Value] = [
                    "@id": .string(identifier.description),
                    "id": .int(Int(identifier.rowID)),
                    "status": .string("ok"),
                    "encoding": .string("base64"),
                    "rfc822": .string(rfc822.base64EncodedString()),
                    "size": .int(rfc822.count),
                    "emlxBase64": .string(data.base64EncodedString()),
                    "emlxSize": .int(data.count),
                ]
                object["emlx"] = .object([
                    "path": location.map { Value.string($0.path.path) } ?? .null,
                    "kind": location.map { Value.string($0.kind) } ?? .null,
                ])
                return .object(object)
            }
            if let partID {
                return try self.bodyPartValue(
                    partID: partID,
                    identifier: identifier,
                    reader: reader,
                    row: row,
                    loaded: loaded,
                    maxChars: maxChars
                )
            }
            let (text, format) = MailMimeParts.bodyText(
                parts: loaded.parts,
                html: htmlFlag,
                fallback: loaded.content
            )
            let cut = MailTextTruncation.truncated(text, maxChars: maxChars)
            var object: [String: Value] = [
                "@id": .string(identifier.description),
                "id": .int(Int(identifier.rowID)),
                "status": .string("ok"),
                "text": .string(cut.text),
                "body": .string(cut.text),
                "bodyFormat": .string(format),
                "encodingFormat": .string(format == "html" ? "text/html" : "text/plain"),
                "truncated": .bool(cut.truncated),
                "bodyAvailability": .string("available"),
            ]
            object["emlx"] = .object([
                "path": location.map { Value.string($0.path.path) } ?? .null,
                "kind": location.map { Value.string($0.kind) } ?? .null,
            ])
            return .object(object)
        }
        return addingMatches(result, matches: resolved.matches)
    }

    /// `mail_messages_body --part`: a downloaded text part as text, anything
    /// else as base64 bytes, or the reason there are none.
    private func bodyPartValue(
        partID: String,
        identifier: Envelope.Message.Identifier,
        reader: MailIndexReader,
        row: MailIndexMessageRow,
        loaded: (content: Envelope.Content?, parts: [MailMimePart], data: Data?),
        maxChars: Int
    ) throws -> Value {
        var object: [String: Value] = [
            "@id": .string(identifier.description),
            "id": .int(Int(identifier.rowID)),
            "part": .string(partID),
        ]
        if let part = loaded.parts.first(where: { $0.partID == partID }),
            part.contentType.hasPrefix("text/"), part.downloaded, !part.isStub
        {
            let text = MailMimeParts.decodeText(part)
            let cut = MailTextTruncation.truncated(text, maxChars: maxChars)
            object["status"] = .string("ok")
            object["contentType"] = .string(part.contentType)
            object["body"] = .string(cut.text)
            object["text"] = .string(cut.text)
            object["truncated"] = .bool(cut.truncated)
            object["bodyFormat"] = .string(part.contentType == "text/html" ? "html" : "text")
            object["bodyAvailability"] = .string("available")
            return .object(object)
        }
        let maximumBytes = 4 * 1024 * 1024
        let entries = try attachmentEntries(reader: reader, row: row, parts: loaded.parts)
        guard let entry = entries.first(where: { $0.partID == partID }) else {
            object["status"] = .string("partial")
            object["bodyAvailability"] = .string("not_found")
            object["warnings"] = .array([.string("part_not_found")])
            return .object(object)
        }
        let contentType = entry.contentType ?? MailAttachments.guessedMimeType(name: entry.name)
        if let contentType {
            object["contentType"] = .string(contentType)
        }
        var data: Data?
        var tooLargeSize: Int?
        if let path = entry.path {
            let bounded = MailAttachments.boundedData(path, maxBytes: maximumBytes)
            data = bounded.data
            tooLargeSize = bounded.tooLargeSize
        }
        if data == nil, tooLargeSize == nil, let part = entry.part, part.downloaded, !part.isStub {
            if part.payloadCount > maximumBytes {
                tooLargeSize = part.payloadCount
            } else {
                data = part.payload
            }
        }
        guard let data else {
            object["status"] = .string("partial")
            if let tooLargeSize {
                object["bodyAvailability"] = .string("too_large")
                object["size"] = .int(tooLargeSize)
                object["maxBytes"] = .int(maximumBytes)
                object["warnings"] = .array([.string("part_too_large")])
            } else {
                object["bodyAvailability"] = .string("not_downloaded")
                object["size"] = entry.size.map { Value.int($0) } ?? .null
                object["warnings"] = .array([.string("part_not_downloaded")])
            }
            return .object(object)
        }
        object["status"] = .string("ok")
        object["encoding"] = .string("base64")
        object["bytes"] = .string(data.base64EncodedString())
        object["size"] = .int(data.count)
        return .object(object)
    }

    /// `mail_messages_links`: rich links, HTML targets, body URLs.
    private func messageLinks(in arguments: [String: Value]) async throws -> Value {
        let resolved = try await resolvedMessage(in: arguments)
        let identifier = resolved.identifier
        let result = try await withMailIndex { reader, store -> Value in
            guard let row = try reader.row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else {
                throw Envelope.MailError.messageNotFound
            }
            var links: [Value] = []
            var seen = Set<String>()
            let hasRichTables =
                reader.schema.hasTable("rich_links") && reader.schema.hasTable("message_rich_links")
            if hasRichTables {
                for rich in try reader.richLinks(globalMessageID: row.globalMessageID) {
                    var object: [String: Value] = ["source": .string("rich_links")]
                    object["title"] = rich.title.map(Value.string) ?? .null
                    object["url"] = rich.url.map(Value.string) ?? .null
                    if let url = rich.url {
                        seen.insert(url)
                    }
                    links.append(.object(object))
                }
            }
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            var derived = 0
            if let htmlPart = loaded.parts.first(where: {
                $0.contentType == "text/html" && !$0.isAttachment && $0.downloaded && !$0.isStub
            }) {
                for href in MailHTMLText.hrefs(in: MailMimeParts.decodeText(htmlPart)) where derived < 100 {
                    guard seen.insert(href).inserted else { continue }
                    links.append(.object(["source": .string("html"), "url": .string(href)]))
                    derived += 1
                }
            }
            let bodyText =
                loaded.content?.body
                ?? MailMimeParts.bodyText(parts: loaded.parts, html: false, fallback: nil).text
            for url in MailLinks.urls(in: bodyText) where derived < 100 {
                guard seen.insert(url).inserted else { continue }
                links.append(.object(["source": .string("body"), "url": .string(url)]))
                derived += 1
            }
            var object: [String: Value] = [
                "@id": .string(identifier.description),
                "id": .int(Int(identifier.rowID)),
                "links": .array(links),
            ]
            if !hasRichTables {
                object["unavailable"] = .object([
                    "richLinks": .string(
                        "This store's index has no rich_links/message_rich_links tables, so no rich links can be listed; HTML targets and body URLs still answer."
                    )
                ])
            }
            if loaded.data == nil, links.isEmpty {
                object["status"] = .string("partial")
                object["bodyAvailability"] = .string("not_downloaded")
                object["warnings"] = .array([.string("emlx_missing")])
            }
            return .object(object)
        }
        return addingMatches(result, matches: resolved.matches)
    }

    /// `mail_messages_events`: calendar events for one message — the
    /// index events table's rows first, then the VEVENTs declared in its
    /// iCalendar parts, as the engine's `events` command joins them.
    /// A message with no local file and no table events is partial with
    /// bodyAvailability not_downloaded, never an empty list claimed ok.
    private func messageEvents(in arguments: [String: Value]) async throws -> Value {
        let resolved = try await resolvedMessage(in: arguments)
        let identifier = resolved.identifier
        let result = try await withMailIndex { reader, store -> Value in
            guard let row = try reader.row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else {
                throw Envelope.MailError.messageNotFound
            }
            var events: [Value] = []
            var unavailable: [String: String] = [:]
            if reader.schema.hasTable("events"), reader.schema.hasColumn("events", "message_id") {
                events += try reader.eventRows(messageRowID: row.rowID).map { event in
                    .object([
                        "source": .string("table"),
                        "start": event.start.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                        "end": event.end.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                        "location": event.location.map(Value.string) ?? .null,
                        "allDay": .bool(event.allDay),
                        "uid": event.uid.map(Value.string) ?? .null,
                        "responseRequested": .bool(event.responseRequested),
                    ])
                }
            } else {
                unavailable["events"] =
                    "This store's index has no events table, so calendar events Mail extracted into the index cannot be listed; events in the message's iCalendar parts still answer."
            }
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            for ics in MailCalendarEvents.payloads(in: loaded.parts) {
                events += MailCalendarEvents.parseVEvents(ics)
            }
            var object: [String: Value] = [
                "@id": .string(identifier.description),
                "id": .int(Int(identifier.rowID)),
                "events": .array(events),
            ]
            if !unavailable.isEmpty {
                object["unavailable"] = .object(unavailable.mapValues(Value.string))
            }
            if loaded.data == nil, events.isEmpty {
                object["status"] = .string("partial")
                object["bodyAvailability"] = .string("not_downloaded")
                object["warnings"] = .array([.string("emlx_missing")])
            }
            return .object(object)
        }
        return addingMatches(result, matches: resolved.matches)
    }

    /// The `.emlx` location the engine's locator resolves for one row, when
    /// the store UUID and mailbox URL are known.
    private func emlxLocation(reader: MailIndexReader, row: MailIndexMessageRow) -> MailLocator.EmlxLocation? {
        guard let mailboxURL = row.mailboxURL else { return nil }
        return MailLocator.locateEmlx(
            versionURL: reader.versionURL,
            mailboxURL: mailboxURL,
            storeUUID: reader.storeUUID(),
            rowID: row.rowID
        )
    }

    /// Attachment rows in the shape `mail_messages_attachments` reports.
    private func attachmentValues(_ entries: [MailAttachmentEntry]) -> [Value] {
        entries.enumerated().map { index, entry in
            [
                "index": .int(index),
                "partId": .string(entry.partID),
                "name": entry.name.map(Value.string) ?? .null,
                "encodingFormat": entry.contentType.map(Value.string) ?? .null,
                "isStoredSeparately": .bool(entry.isStoredSeparately),
                "size": entry.size.map { Value.int($0) } ?? .null,
                "downloaded": .bool(entry.downloaded),
                "stub": .bool(entry.stub),
                "path": entry.path.flatMap { Value.string($0.path) } ?? .null,
            ] as [String: Value]
        }
        .map(Value.object)
    }

    /// Recipients and labels for a full row: the index tables when this
    /// store records them, recipients from the To/Cc/Bcc headers when it
    /// has no recipients table, and a named gap in `unavailable` either way.
    private func fullRowAugment(
        row: MailIndexMessageRow,
        reader: MailIndexReader,
        mailboxesByRowID: [Int64: Envelope.Mailbox],
        content: Envelope.Content?
    ) throws -> (recipients: Value, labels: Value, unavailable: [String: String]) {
        var unavailable: [String: String] = [:]
        var labels: [Value] = []
        if reader.schema.hasTable("labels"),
            reader.schema.hasColumn("labels", "message_id"),
            reader.schema.hasColumn("labels", "mailbox_id")
        {
            let byMessage = try reader.labels(forRowIDs: [row.rowID])
            for mailboxRowID in byMessage[row.rowID] ?? [] {
                if let mailbox = mailboxesByRowID[mailboxRowID] {
                    labels.append(mailbox.value)
                } else {
                    labels.append(.object(["@id": .string("\(row.storeName):\(mailboxRowID)")]))
                }
            }
        } else {
            unavailable["labels"] =
                "This store's index has no labels table, so label-only mailbox membership cannot be listed."
        }
        var recipients: [Value] = []
        if reader.schema.hasTable("recipients") {
            for recipient in try reader.recipients(messageRowID: row.rowID) {
                var typeObject: [String: Value] = ["name": .null]
                if let code = recipient.typeCode {
                    typeObject["code"] = .int(Int(code))
                    typeObject["name"] = MailRecipientType.name(code: code).map(Value.string) ?? .null
                }
                recipients.append(
                    .object([
                        "address": recipient.address.map(Value.string) ?? .null,
                        "name": recipient.comment.map(Value.string) ?? .null,
                        "email": recipient.address.map(Value.string) ?? .null,
                        "type": .object(typeObject),
                        "position": recipient.position.map { Value.int(Int($0)) } ?? .null,
                    ])
                )
            }
        } else if let content {
            recipients = Self.recipientsFromHeaders(content.headers)
            unavailable["recipients"] =
                "This store's index has no recipients table, so recipients are read from the To, Cc and Bcc headers instead of the index."
        } else {
            unavailable["recipients"] =
                "This store's index has no recipients table and the message file could not be read, so recipients cannot be listed."
        }
        return (.array(recipients), .array(labels), unavailable)
    }

    /// To/Cc/Bcc recipients parsed from decoded headers.
    private static func recipientsFromHeaders(_ headers: [Envelope.Content.Header]) -> [Value] {
        let fields: [(String, Int64)] = [("to", 0), ("cc", 1), ("bcc", 2)]
        var recipients: [Value] = []
        var position: Int64 = 0
        for (field, code) in fields {
            for header in headers where header.name.lowercased() == field {
                for piece in header.value.split(separator: ",") {
                    let raw = piece.trimmingCharacters(in: .whitespaces)
                    guard !raw.isEmpty else { continue }
                    var name: String?
                    var address = raw
                    if let open = raw.firstIndex(of: "<"), let close = raw.lastIndex(of: ">"),
                        open < close
                    {
                        address = String(raw[raw.index(after: open) ..< close])
                        let display = String(raw[..<open]).trimmingCharacters(in: .whitespaces)
                        if !display.isEmpty {
                            name = display.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        }
                    }
                    recipients.append(
                        .object([
                            "address": .string(address),
                            "name": name.map(Value.string) ?? .null,
                            "email": .string(address),
                            "type": .object([
                                "code": .int(Int(code)),
                                "name": .string(MailRecipientType.name(code: code) ?? ""),
                            ]),
                            "position": .int(Int(position)),
                        ])
                    )
                    position += 1
                }
            }
        }
        return recipients
    }

    /// `mail_show`: the full row plus body, location, and attachments.
    private func messageShow(in arguments: [String: Value]) async throws -> Value {
        guard try argument("id", in: arguments, as: \.stringValue) != nil else {
            throw MailError.invalidArgument("id is required")
        }
        let htmlFlag = try argument("html", in: arguments, as: \.boolValue) ?? false
        let maxChars =
            (try argument("maxChars", in: arguments, as: \.intValue)
                ?? argument("max_chars", in: arguments, as: \.intValue)) ?? 20_000
        guard (1 ... 200_000).contains(maxChars) else {
            throw MailError.invalidArgument("maxChars must be 1 through 200000")
        }
        let resolved = try await resolvedMessage(in: arguments)
        let identifier = resolved.identifier
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let mailboxesByRowID = Dictionary(
            mailboxes.map { ($0.id.rowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return try await withMailIndex { reader, store -> Value in
            guard let row = try reader.row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else {
                throw Envelope.MailError.messageNotFound
            }
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            var object = row.value(forFields: .full).objectValue ?? [:]
            var unavailable: [String: String] = [:]
            let augment = try self.fullRowAugment(
                row: row,
                reader: reader,
                mailboxesByRowID: mailboxesByRowID,
                content: loaded.content
            )
            object["recipients"] = augment.recipients
            object["labels"] = augment.labels
            for (key, value) in augment.unavailable { unavailable[key] = value }
            let entries = try self.attachmentEntries(reader: reader, row: row, parts: loaded.parts)
            object["attachments"] = .array(self.attachmentValues(entries))
            let location = self.emlxLocation(reader: reader, row: row)
            object["emlx"] = .object([
                "path": location.map { Value.string($0.path.path) } ?? .null,
                "kind": location.map { Value.string($0.kind) } ?? .null,
            ])
            if loaded.data == nil {
                object["status"] = .string("partial")
                object["bodyAvailability"] = .string("not_downloaded")
                object["warnings"] = .array([.string("emlx_missing")])
                unavailable["body"] =
                    "Mail has no readable local file for this message, so its body cannot be read; nothing was fetched from the server."
                if location == nil {
                    unavailable["emlx"] =
                        "The .emlx path could not be resolved through the locator (this store's index records no store UUID in properties, or the mailbox URL is unknown), so no local path can be named."
                }
            } else {
                let (text, format) = MailMimeParts.bodyText(
                    parts: loaded.parts,
                    html: htmlFlag,
                    fallback: loaded.content
                )
                let cut = MailTextTruncation.truncated(text, maxChars: maxChars)
                object["status"] = .string("ok")
                object["body"] = .string(cut.text)
                object["bodyFormat"] = .string(format)
                object["truncated"] = .bool(cut.truncated)
                object["bodyAvailability"] = .string("available")
            }
            if let matches = resolved.matches {
                object["matches"] = .int(matches)
            }
            if !unavailable.isEmpty {
                object["unavailable"] = .object(unavailable.mapValues(Value.string))
            }
            return .object(object)
        }
    }

    /// `mail_info`: the full record, or every row a reference names (`all`).
    private func messageInfo(in arguments: [String: Value]) async throws -> Value {
        guard let idText = try argument("id", in: arguments, as: \.stringValue),
            let reference = MailMessageRef.parse(idText)
        else {
            throw MailError.invalidArgument(
                "id must be a message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
            )
        }
        if case .conv = reference {
            throw MailError.invalidArgument("conv: is only valid for mail_thread")
        }
        let all = try argument("all", in: arguments, as: \.boolValue) ?? false
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let mailboxesByRowID = Dictionary(
            mailboxes.map { ($0.id.rowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return try await withMailIndex { reader, store -> Value in
            let found = try reader.rows(for: reference)
            guard let row = found.first else {
                throw MailError.invalidArgument("message not found: \(idText)")
            }
            var unavailable: [String: String] = [:]
            let hasLabels =
                reader.schema.hasTable("labels")
                && reader.schema.hasColumn("labels", "message_id")
                && reader.schema.hasColumn("labels", "mailbox_id")
            if all {
                var rows: [Value] = []
                let labelsByMessage =
                    hasLabels
                    ? try reader.labels(forRowIDs: found.map(\.rowID)) : [:]
                for entry in found {
                    var object: [String: Value] = [
                        "@id": .string(entry.idText),
                        "id": .int(Int(entry.rowID)),
                        "globalMessageId": entry.globalMessageID.map { Value.int(Int($0)) } ?? .null,
                        "conversationId": entry.conversationID.map { Value.int(Int($0)) } ?? .null,
                        "threadRef": entry.conversationID.map { Value.string("conv:\($0)") } ?? .null,
                        "deleted": .bool(entry.deletedFlag ?? false),
                    ]
                    object["mailbox"] =
                        entry.mailboxRowID.flatMap { mailboxRowID in
                            mailboxesByRowID[mailboxRowID]
                        }.map(\.value) ?? .null
                    object["labels"] = .array(
                        (labelsByMessage[entry.rowID] ?? []).map { mailboxRowID in
                            mailboxesByRowID[mailboxRowID].map(\.value)
                                ?? .object(["@id": .string("\(entry.storeName):\(mailboxRowID)")])
                        }
                    )
                    rows.append(.object(object))
                }
                if !hasLabels {
                    unavailable["labels"] =
                        "This store's index has no labels table, so label-only mailbox membership cannot be listed."
                }
                var result: [String: Value] = [
                    "status": .string("ok"),
                    "reference": .string(idText),
                    "matches": .int(found.count),
                    "rows": .array(rows),
                ]
                if !unavailable.isEmpty {
                    result["unavailable"] = .object(unavailable.mapValues(Value.string))
                }
                return .object(result)
            }

            let identifier = Envelope.Message.Identifier(row.idText)
            let loaded: (content: Envelope.Content?, parts: [MailMimePart], data: Data?)
            if let identifier, row.mailboxRowID != nil {
                loaded = await self.loadedMessageParts(of: identifier, using: store)
            } else {
                loaded = (nil, [], nil)
            }
            var object = row.value(forFields: .full).objectValue ?? [:]
            let augment = try self.fullRowAugment(
                row: row,
                reader: reader,
                mailboxesByRowID: mailboxesByRowID,
                content: loaded.content
            )
            object["recipients"] = augment.recipients
            object["labels"] = augment.labels
            for (key, value) in augment.unavailable { unavailable[key] = value }

            let location = self.emlxLocation(reader: reader, row: row)
            let trailer = loaded.data.flatMap { MailMimeParts.trailer(in: $0) }
            object["emlx"] = .object([
                "path": location.map { Value.string($0.path.path) } ?? .null,
                "kind": location.map { Value.string($0.kind) } ?? .null,
                "trailer": trailer.map { MailPlists.value(from: $0) } ?? .null,
            ])

            if reader.schema.hasTable("server_messages") {
                if let server = try reader.serverState(messageRowID: row.rowID) {
                    object["server"] = .object([
                        "junkLevel": Self.junkLevelValue(code: server.junkLevel),
                        "draft": server.draft.map(Value.bool) ?? .null,
                        "forwarded": server.forwarded.map(Value.bool) ?? .null,
                        "redirected": server.redirected.map(Value.bool) ?? .null,
                        "remoteId": server.remoteID.map(Value.string) ?? .null,
                    ])
                } else {
                    object["server"] = .null
                }
            } else {
                object["server"] = .null
                unavailable["serverMessages"] =
                    "This store's index has no server_messages table, so the server-side state (junk level, draft/forwarded/redirected, remote id) cannot be read."
            }

            let hasRichTables =
                reader.schema.hasTable("rich_links") && reader.schema.hasTable("message_rich_links")
            if hasRichTables {
                object["richLinks"] = .array(
                    try reader.richLinks(globalMessageID: row.globalMessageID).map { rich in
                        .object([
                            "source": .string("rich_links"),
                            "title": rich.title.map(Value.string) ?? .null,
                            "url": rich.url.map(Value.string) ?? .null,
                        ])
                    }
                )
            } else {
                object["richLinks"] = .array([])
                unavailable["richLinks"] =
                    "This store's index has no rich_links/message_rich_links tables, so no rich links can be listed."
            }

            if reader.schema.hasTable("events") {
                object["events"] = .array(
                    try reader.eventRows(messageRowID: row.rowID).map { event in
                        .object([
                            "source": .string("table"),
                            "start": event.start.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                            "end": event.end.map { Value.string($0.formatted(.iso8601)) } ?? .null,
                            "location": event.location.map(Value.string) ?? .null,
                            "allDay": .bool(event.allDay),
                            "uid": event.uid.map(Value.string) ?? .null,
                            "responseRequested": .bool(event.responseRequested),
                        ])
                    }
                )
            } else {
                object["events"] = .array([])
                unavailable["events"] =
                    "This store's index has no events table, so calendar events Mail extracted into the index cannot be listed."
            }

            if reader.schema.hasGeneratedSummaries {
                let blob = try reader.summaryBlob(for: row)
                let decoded = MailSummaries.decode(blob)
                if decoded.topLine != nil || decoded.synopsis != nil {
                    object["generatedSummary"] = .object([
                        "topLine": decoded.topLine.map(Value.string) ?? .null,
                        "synopsis": decoded.synopsis.map(Value.string) ?? .null,
                    ])
                } else if blob != nil {
                    object["generatedSummary"] = .object(["present": .bool(true)])
                } else {
                    object["generatedSummary"] = .null
                }
            } else {
                object["generatedSummary"] = .null
                unavailable["generatedSummary"] =
                    "This store's index has no generated_summary column or generated_summaries table, so no generated summary can be read."
            }

            if loaded.data != nil {
                object["status"] = .string("ok")
                object["bodyAvailability"] = .string("available")
                var headerMap: [String: Value] = [:]
                var headerOrder: [String] = []
                let headerPairs: [(String, String)] =
                    loaded.content.map { $0.headers.map { ($0.name, $0.value) } }
                    ?? loaded.data.flatMap { MailMimeParts.topLevelHeaders(in: $0) } ?? []
                for (name, value) in headerPairs {
                    if let existing = headerMap[name]?.stringValue {
                        headerMap[name] = .string(existing + "\n" + value)
                    } else {
                        headerMap[name] = .string(value)
                        headerOrder.append(name)
                    }
                }
                _ = headerOrder
                object["headers"] = .object(headerMap)
                let entries = try self.attachmentEntries(reader: reader, row: row, parts: loaded.parts)
                object["attachments"] = .array(self.attachmentValues(entries))
            } else {
                object["status"] = .string("partial")
                object["bodyAvailability"] = .string("not_downloaded")
                object["warnings"] = .array([.string("emlx_missing")])
                unavailable["body"] =
                    "Mail has no readable local file for this message, so its headers and attachments cannot be read; nothing was fetched from the server."
                if location == nil {
                    unavailable["emlx"] =
                        "The .emlx path could not be resolved through the locator (this store's index records no store UUID in properties, or the mailbox URL is unknown), so no local path can be named."
                }
            }
            if reference.isMultiMatch {
                object["matches"] = .int(found.count)
            }
            if !unavailable.isEmpty {
                object["unavailable"] = .object(unavailable.mapValues(Value.string))
            }
            return .object(object)
        }
    }

    /// The server junk level as the engine decodes it (engine/rows.py).
    private static func junkLevelValue(code: Int64?) -> Value {
        guard let code else { return .null }
        let names: [Int64: String] = [0: "none", 1: "low", 2: "junk"]
        return .object([
            "code": .int(Int(code)),
            "name": names[code].map(Value.string) ?? .null,
            "inferred": .bool(true),
        ])
    }

    /// `mail_thread`: one conversation by threadRef, message @id, row number, mid:, or gid:.
    private func thread(in arguments: [String: Value]) async throws -> Value {
        guard let idText = try argument("id", in: arguments, as: \.stringValue) else {
            throw MailError.invalidArgument("id is required")
        }
        guard let reference = MailMessageRef.parse(idText) else {
            throw MailError.invalidArgument(
                "id must be a threadRef (conv:<id>), a message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
            )
        }
        let bodies = try argument("bodies", in: arguments, as: \.boolValue) ?? false
        let maxChars =
            try argument("maxChars", in: arguments, as: \.intValue)
            ?? argument("max_chars", in: arguments, as: \.intValue) ?? 20_000
        guard (1 ... 200_000).contains(maxChars) else {
            throw MailError.invalidArgument("maxChars must be 1 through 200000")
        }
        // Bodies are whole-message reads, one per message: past this many the
        // thread lists rows without loading bodies, and says so per message.
        let maximumThreadBodies = 200
        let resolved = try await withMailIndex {
            reader,
            store -> (
                rows: [MailIndexMessageRow], matches: Int?, truncated: Bool, contents: [Int64: Envelope.Content]
            ) in
            var matches: Int?
            let conversationID: Int64
            switch reference {
            case .conv(let value):
                conversationID = value
            case .envelope:
                let found = try reader.rows(for: reference)
                guard let first = found.first else { throw Envelope.MailError.messageNotFound }
                guard let value = first.conversationID else {
                    throw MailError.invalidArgument(
                        "message \(idText) has no conversation_id in the index, so it names no thread"
                    )
                }
                conversationID = value
            case .rowID, .mid, .gid:
                let found = try reader.rows(for: reference)
                guard let first = found.first else {
                    throw MailError.invalidArgument("message not found: \(idText)")
                }
                if reference.isMultiMatch { matches = found.count }
                guard let value = first.conversationID else {
                    throw MailError.invalidArgument(
                        "message \(idText) has no conversation_id in the index, so it names no thread"
                    )
                }
                conversationID = value
            }
            let (rows, truncated) = try reader.conversationRows(conversationID: conversationID)
            guard !rows.isEmpty else {
                throw MailError.invalidArgument("thread not found: \(idText)")
            }
            // Bodies through the store already open here, not a fresh
            // bookmark/scope/store pass per message.
            var contents: [Int64: Envelope.Content] = [:]
            if bodies {
                for row in rows.prefix(maximumThreadBodies) where row.mailboxRowID != nil {
                    guard let identifier = Envelope.Message.Identifier(row.idText) else { continue }
                    let content: Envelope.Content
                    do {
                        content = try await store.readMessage(identifier) { file in
                            try Envelope.Content(emlx: file.data, expectedMessageID: file.message.messageID)
                        }
                    } catch { continue }
                    contents[row.rowID] = content
                }
            }
            return (rows, matches, truncated, contents)
        }
        var objects: [Value] = []
        for (index, row) in resolved.rows.enumerated() {
            var object = row.value(forFields: .full).objectValue ?? [:]
            if bodies, index >= maximumThreadBodies {
                object["bodyAvailability"] = .string("not_loaded")
                object["warnings"] = .array([.string("thread_bodies_limit")])
            } else if bodies {
                object["bodyAvailability"] = .string("not_downloaded")
                object["warnings"] = .array([.string("emlx_missing")])
                if let content = resolved.contents[row.rowID] {
                    let cut = MailTextTruncation.truncated(content.body, maxChars: maxChars)
                    object["body"] = .string(cut.text)
                    object["bodyFormat"] = .string(content.mediaType == "text/html" ? "html" : "text")
                    object["bodyAvailability"] = .string("available")
                    object["truncated"] = .bool(cut.truncated)
                    object.removeValue(forKey: "warnings")
                }
            }
            objects.append(.object(object))
        }
        var thread = MailThreads.threadObject(
            conversationID: resolved.rows.first?.conversationID,
            messages: objects,
            rows: resolved.rows
        )
        if let matches = resolved.matches {
            thread["matches"] = .int(matches)
        }
        if resolved.truncated {
            thread["truncated"] = .bool(true)
            thread["warnings"] = .array([
                .string(
                    "This thread has over \(MailIndexReader.maximumThreadRows) messages, so only the newest \(MailIndexReader.maximumThreadRows) are listed here."
                )
            ])
        }
        return .object(thread)
    }

    /// `mail_categories`: the engine's category counts rollup over an inbox-scoped count query.
    private func categoryCounts(in arguments: [String: Value]) async throws -> Value {
        let account = try argument("account", in: arguments, as: \.stringValue)
        let mailbox = try argument("mailbox", in: arguments, as: \.stringValue)
        let allMailboxes =
            try argument("allMailboxes", in: arguments, as: \.boolValue)
            ?? argument("all_mailboxes", in: arguments, as: \.boolValue) ?? false
        let unreadOnly = try argument("unread", in: arguments, as: \.boolValue) ?? false
        let since = try sinceDate(in: arguments)

        // The engine's counts scope: a mailbox token wins, then all_mailboxes
        // within the account, else the account's inbox mailboxes.
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        var inboxScope: [Int64]?
        if account != nil || mailbox != nil {
            let resolution = try MailSearchScope.resolve(
                account: account,
                mailbox: mailbox,
                mailboxes: mailboxes.map {
                    MailSearchScope.Row(
                        idDescription: $0.id.description,
                        rowID: $0.id.rowID,
                        name: $0.name,
                        url: $0.url,
                        role: $0.role,
                        accountID: $0.account?.id,
                        accountEmail: $0.account?.email
                    )
                }
            )
            if mailbox != nil {
                inboxScope = resolution.mailboxRowIDs.map { $0.sorted() }
            } else if allMailboxes {
                inboxScope = resolution.mailboxRowIDs.map { $0.sorted() }
            } else if let accountRowIDs = resolution.mailboxRowIDs {
                inboxScope =
                    mailboxes
                    .filter { accountRowIDs.contains($0.id.rowID) && $0.role == .inbox }
                    .map(\.id.rowID)
                    .sorted()
            }
        } else if !allMailboxes {
            inboxScope = mailboxes.filter { $0.role == .inbox }.map(\.id.rowID).sorted()
        }
        let scope = MailIndexScope(
            mailboxRowIDs: inboxScope,
            unreadOnly: unreadOnly,
            since: since,
            excludeDeleted: true
        )
        return try withMailIndex { reader, _ in
            let rollup = MailCategories.rollup(rows: try reader.categoryCountRows(scope: scope))
            return .object(rollup)
        }
    }

    /// `mail_messages_high_impact`: the engine's `high-impact` list —
    /// messages Mail marked high-impact (`model_high_impact = 1`),
    /// cross-mailbox with the common list arguments.
    private func highImpactList(in arguments: [String: Value]) async throws -> Value {
        try await indexList(arguments: arguments, predicate: .highImpact)
    }

    /// `mail_messages_send_later`: the engine's `send-later` list —
    /// messages with a send-later date, plus every row filed in a Send
    /// Later mailbox, as `send_later_sql_predicate` joins them. Without
    /// the date column only the mailbox half can be named, and that is
    /// said under unavailable; with neither half the predicate refuses
    /// naming the column instead of estimating.
    private func sendLaterList(in arguments: [String: Value]) async throws -> Value {
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        let (directory, _) = accountDirectory(mailboxes: mailboxes)
        let roles = resolvedMailboxRoles(mailboxes: mailboxes, directory: directory)
        let sendLaterRowIDs =
            mailboxes
            .filter { roles[$0.id.rowID]?.role == .sendLater }
            .map(\.id.rowID)
            .sorted()
        let schema = try withMailIndex { reader, _ in reader.schema }
        var unavailable: [String: String] = [:]
        if !schema.hasColumn("message_global_data", "send_later_date") {
            unavailable["sendLaterDate"] =
                "This store's index has no message_global_data.send_later_date column, so only rows filed in Send Later mailboxes are listed; the scheduled date itself cannot be read."
        }
        return try await indexList(
            arguments: arguments,
            predicate: .sendLater(mailboxRowIDs: sendLaterRowIDs),
            unavailable: unavailable
        )
    }

    /// The `search`/`limit`/`offset` arguments of the businesses and
    /// senders table lists, clamped as every native list clamps them.
    private func tableListArguments(in arguments: [String: Value]) throws -> (
        search: String?, limit: Int, offset: Int
    ) {
        let limit = try argument("limit", in: arguments, as: \.intValue) ?? 50
        guard (1 ... maximumToolLimit).contains(limit) else {
            throw MailError.invalidArgument("limit must be 1 through 500")
        }
        let offset = try argument("offset", in: arguments, as: \.intValue) ?? 0
        guard (0 ... maximumOffset).contains(offset) else {
            throw MailError.invalidArgument("offset must be 0 through 100000")
        }
        return (try argument("search", in: arguments, as: \.stringValue), limit, offset)
    }

    /// `mail_businesses_list`: the businesses table, as the engine's
    /// `businesses` command lists it, with an exact matching count.
    private func businessesList(in arguments: [String: Value]) async throws -> Value {
        let (search, limit, offset) = try tableListArguments(in: arguments)
        return try withMailIndex { reader, _ -> Value in
            let result = try reader.businessRows(search: search, limit: limit, offset: offset)
            return .object([
                "@context": .string("https://schema.org"),
                "@type": .string("ItemList"),
                "itemListElement": .array(result.items),
                "count": .int(result.count),
                "offset": .int(offset),
                "limit": .int(limit),
            ])
        }
    }

    /// `mail_senders_list`: the senders table, as the engine's `senders`
    /// command lists it, with an exact matching count.
    private func sendersList(in arguments: [String: Value]) async throws -> Value {
        let (search, limit, offset) = try tableListArguments(in: arguments)
        return try withMailIndex { reader, _ -> Value in
            let result = try reader.senderRows(search: search, limit: limit, offset: offset)
            return .object([
                "@context": .string("https://schema.org"),
                "@type": .string("ItemList"),
                "itemListElement": .array(result.items),
                "count": .int(result.count),
                "offset": .int(offset),
                "limit": .int(limit),
            ])
        }
    }

    /// `mail_vips_list`: VIPs.plist entries and VIPMailboxes.plist
    /// unread counts, as the engine's `vips` command reports them.
    private func vipsList() throws -> Value {
        try withMailData { mailData in
            let vips = MailPlists.vips(
                in: readPlist(at: mailData.appendingPathComponent(MailPlists.vipsName))
            )
            let mailboxes = MailPlists.vipMailboxes(
                in: readPlist(at: mailData.appendingPathComponent(MailPlists.vipMailboxesName))
            )
            return .object([
                "vips": .array(vips),
                "vipMailboxes": .array(mailboxes),
                "count": .int(vips.count),
            ])
        }
    }

    /// `mail_flags_list`: FlagMailboxes.plist rows, with flag names from
    /// Mail's preferences attached when they can be read.
    private func flagsList() throws -> Value {
        try withMailData { mailData in
            let rows = MailPlists.flagMailboxes(
                in: readPlist(at: mailData.appendingPathComponent(MailPlists.flagMailboxesName))
            )
            let named = MailPlists.applyingFlagNames(rows, prefs: mailFlagPrefs())
            return .object([
                "flags": .array(named),
                "count": .int(named.count),
            ])
        }
    }

    /// Mail's com.apple.mail preferences, for flag names: the container
    /// copy first, then the home Library copy, as the engine's
    /// `read_mail_prefs` tries them. A process that cannot read either
    /// loses the names, not the command.
    private func mailFlagPrefs() -> Any? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for candidate in [
            home.appendingPathComponent(
                "Library/Containers/com.apple.mail/Data/Library/Preferences/com.apple.mail.plist"
            ),
            home.appendingPathComponent("Library/Preferences/com.apple.mail.plist"),
        ] {
            if let plist = readPlist(at: candidate), plist is [String: Any] {
                return plist
            }
        }
        return nil
    }

    /// `mail_index_schema`: the engine's `schema` census over this
    /// store's Envelope Index — tables, columns, row counts, optional
    /// columns, features, and warnings.
    private func indexSchema() throws -> Value {
        try withMailIndex { reader, _ in
            let census = try reader.schemaCensus()
            return MailSchemaCensus.value(
                schema: reader.schema,
                storeName: reader.storeName,
                properties: census.properties.mapValues(MailIndexReader.value(from:)),
                counts: census.counts,
                failedTables: census.censusFailures,
                biome: MailSchemaCensus.biomeStatus(
                    mailRoot: reader.versionURL.deletingLastPathComponent()
                )
            )
        }
    }

    /// `mail_summaries`: one message's decoded summary, or the list of messages that have one.
    private func summaries(in arguments: [String: Value]) async throws -> Value {
        let account = try argument("account", in: arguments, as: \.stringValue)
        let limit = try argument("limit", in: arguments, as: \.intValue) ?? 50
        guard (1 ... maximumToolLimit).contains(limit) else {
            throw MailError.invalidArgument("limit must be 1 through 500")
        }
        let offset = try argument("offset", in: arguments, as: \.intValue) ?? 0
        guard (0 ... maximumOffset).contains(offset) else {
            throw MailError.invalidArgument("offset must be 0 through 100000")
        }
        var accountRowIDs: [Int64]?
        if let account {
            accountRowIDs = try await scopeMailboxRowIDs(account: account, mailbox: nil).rowIDs
        }
        if let idText = try argument("id", in: arguments, as: \.stringValue) {
            guard let reference = MailMessageRef.parse(idText) else {
                throw MailError.invalidArgument(
                    "id must be a message @id from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
                )
            }
            return try withMailIndex { reader, _ in
                let found = try reader.rows(for: reference)
                guard let row = found.first else {
                    throw MailError.invalidArgument("message not found: \(idText)")
                }
                if let accountRowIDs, !(row.mailboxRowID.map(accountRowIDs.contains) ?? false) {
                    throw MailError.invalidArgument("message not found: \(idText)")
                }
                let decoded = MailSummaries.decode(try reader.summaryBlob(for: row))
                var object = row.value(forFields: .full).objectValue ?? [:]
                object["summary"] = .object([
                    "topLine": decoded.topLine.map(Value.string) ?? .null,
                    "synopsis": decoded.synopsis.map(Value.string) ?? .null,
                ])
                if !reader.schema.hasGeneratedSummaries {
                    object["unavailable"] = .object([
                        "generatedSummaries": .string(
                            "This store's index has no generated_summary column or generated_summaries table, so no summary can be decoded for any message."
                        )
                    ])
                }
                if reference.isMultiMatch {
                    object["matches"] = .int(found.count)
                }
                return .object(object)
            }
        }
        let scope = MailIndexScope(
            mailboxRowIDs: accountRowIDs,
            unreadOnly: false,
            since: nil,
            excludeDeleted: true
        )
        return try withMailIndex { reader, _ -> Value in
            try reader.requireListSupport(predicate: .summaries, sort: .received)
            let rows = try reader.listRows(
                predicate: .summaries,
                scope: scope,
                sort: .received,
                limit: limit,
                offset: offset
            )
            let blobs = try reader.summaryBlobs(for: rows)
            let items: [Value] = rows.map { row in
                var object = row.value(forFields: .full).objectValue ?? [:]
                let decoded = MailSummaries.decode(blobs[row.generatedSummaryRef ?? -1])
                object["summary"] = .object([
                    "topLine": decoded.topLine.map(Value.string) ?? .null,
                    "synopsis": decoded.synopsis.map(Value.string) ?? .null,
                ])
                return .object(object)
            }
            let count = try reader.listCount(predicate: .summaries, scope: scope)
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": .array(items),
                "count": .int(count),
                "offset": .int(offset),
                "limit": .int(limit),
            ]
        }
    }

    /// One message's MIME parts, Envelope content, and raw file bytes, read
    /// in one store pass. A message whose file cannot be parsed still lists
    /// its index and on-disk parts, and carries no bytes.
    private func loadedMessageParts(
        of identifier: Envelope.Message.Identifier,
        using store: Envelope.Store
    ) async -> (content: Envelope.Content?, parts: [MailMimePart], data: Data?) {
        do {
            return try await store.readMessage(identifier) { file in
                (
                    try? Envelope.Content(emlx: file.data, expectedMessageID: file.message.messageID),
                    MailMimeParts.parts(in: file.data),
                    file.data
                )
            }
        } catch {
            return (nil, [], nil)
        }
    }

    /// Merges MIME parts, index attachment rows, and on-disk files for one message,
    /// as the engine's attachment listing does.
    private func attachmentEntries(
        reader: MailIndexReader,
        row: MailIndexMessageRow,
        parts: [MailMimePart]
    ) throws -> [MailAttachmentEntry] {
        let dbRows = try reader.attachmentRows(messageRowID: row.rowID)
        let storeUUID = reader.storeUUID()
        return MailAttachments.merged(parts: parts, dbRows: dbRows) { partID, name in
            guard let mailboxURL = row.mailboxURL else { return nil }
            return MailLocator.locateAttachment(
                versionURL: reader.versionURL,
                mailboxURL: mailboxURL,
                storeUUID: storeUUID,
                rowID: row.rowID,
                attachmentID: partID,
                filename: name
            )
        }
    }

    /// `mail_attachment_fetch`: one part's bytes from disk or from the downloaded MIME part.
    private func attachmentFetch(in arguments: [String: Value]) async throws -> Value {
        guard let idText = try argument("id", in: arguments, as: \.stringValue),
            let part = try argument("part", in: arguments, as: \.stringValue)
        else {
            throw MailError.invalidArgument("id and part are required")
        }
        let maxBytes =
            try argument("maxBytes", in: arguments, as: \.intValue)
            ?? argument("max_bytes", in: arguments, as: \.intValue) ?? 262_144
        guard (1 ... 4_194_304).contains(maxBytes) else {
            throw MailError.invalidArgument("maxBytes must be 1 through 4194304")
        }
        let output = try argument("output", in: arguments, as: \.stringValue) ?? "object"
        guard output == "object" || output == "content" else {
            throw MailError.invalidArgument("output must be object or content")
        }
        let resolved = try await resolvedMessage(idText: idText)
        let identifier = resolved.identifier
        return try await withMailIndex { reader, store -> Value in
            guard let row = try reader.row(forRowID: identifier.rowID),
                row.mailboxRowID == identifier.mailboxID
            else {
                throw Envelope.MailError.messageNotFound
            }
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            let entries = try self.attachmentEntries(reader: reader, row: row, parts: loaded.parts)
            guard let entry = entries.first(where: { $0.partID == part }) else {
                return [
                    "@id": .string(identifier.description),
                    "messageIdHeader": row.messageIDHeader.map(Value.string) ?? .null,
                    "status": .string("partial"),
                    "availability": .string("not_found"),
                    "attachment": ["partId": .string(part)],
                ]
            }
            let mimeType = entry.contentType ?? MailAttachments.guessedMimeType(name: entry.name)
            // The bytes come from the file Mail saved beside the message, or from
            // the MIME part inside the message when Mail kept it there. Nothing is
            // fetched from the server: a part Mail has not downloaded says so.
            var data: Data?
            var tooLargeSize: Int?
            if let path = entry.path {
                let bounded = MailAttachments.boundedData(path, maxBytes: maxBytes)
                data = bounded.data
                tooLargeSize = bounded.tooLargeSize
            }
            if data == nil, tooLargeSize == nil, let mimePart = entry.part,
                mimePart.downloaded, !mimePart.isStub
            {
                if mimePart.payloadCount > maxBytes {
                    tooLargeSize = mimePart.payloadCount
                } else {
                    data = mimePart.payload
                }
            }
            var attachment: [String: Value] = [
                "partId": .string(entry.partID),
                "name": entry.name.map(Value.string) ?? .null,
                "encodingFormat": mimeType.map(Value.string) ?? .null,
                "size": entry.size.map { Value.int($0) } ?? .null,
                "downloaded": .bool(entry.downloaded),
                "stub": .bool(entry.stub),
            ]
            guard let data else {
                if let tooLargeSize {
                    attachment["availability"] = .string("too_large")
                    attachment["size"] = .int(tooLargeSize)
                    attachment["maxBytes"] = .int(maxBytes)
                } else {
                    attachment["availability"] = .string("not_downloaded")
                }
                return [
                    "@id": .string(identifier.description),
                    "messageIdHeader": row.messageIDHeader.map(Value.string) ?? .null,
                    "status": .string("partial"),
                    "availability": attachment["availability"] ?? .string("not_downloaded"),
                    "attachment": .object(attachment),
                ]
            }
            let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            attachment["availability"] = .string("available")
            attachment["size"] = .int(data.count)
            attachment["sha256"] = .string(sha256)
            attachment["encoding"] = .string("base64")
            attachment["contentSize"] = .int(data.count)
            attachment["content"] = .string(data.base64EncodedString())
            if output == "content", let mimeType,
                mimeType.hasPrefix("image/") || mimeType.hasPrefix("audio/")
            {
                return .data(mimeType: mimeType, data)
            }
            attachment["@type"] = .string("MediaObject")
            return [
                "@id": .string(identifier.description),
                "messageIdHeader": row.messageIDHeader.map(Value.string) ?? .null,
                "status": .string("ok"),
                "availability": .string("available"),
                "attachment": .object(attachment),
            ]
        }
    }

    /// Resolves a message reference to its Envelope identifier.
    ///
    /// A native @id passes through untouched, as before. A bare row number, mid:,
    /// or gid: is resolved through the direct index reader to the lowest matching
    /// row, and a mid: or gid: that names several rows reports the count under
    /// `matches` at the call site. conv: refuses here; only mail_thread takes it.
    private func resolvedMessage(idText: String) async throws -> ResolvedMessage {
        guard let reference = MailMessageRef.parse(idText) else {
            throw MailError.invalidArgument(
                "id must be a message identifier from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
            )
        }
        switch reference {
        case .envelope(let identifier):
            return ResolvedMessage(identifier: identifier, matches: nil)
        case .conv:
            throw MailError.invalidArgument("conv: is only valid for mail_thread")
        case .rowID, .mid, .gid:
            let rows = try withMailIndex { reader, _ in try reader.rows(for: reference) }
            guard let first = rows.first else {
                throw MailError.invalidArgument("message not found: \(idText)")
            }
            guard first.mailboxRowID != nil,
                let identifier = Envelope.Message.Identifier(first.idText)
            else {
                throw MailError.invalidArgument("message \(idText) has no home mailbox in the index")
            }
            return ResolvedMessage(
                identifier: identifier,
                matches: reference.isMultiMatch ? rows.count : nil
            )
        }
    }

    /// Returns the message reference argument resolved, or throws if it is missing or malformed.
    private func resolvedMessage(in arguments: [String: Value]) async throws -> ResolvedMessage {
        guard let id = try argument("id", in: arguments, as: \.stringValue) else {
            throw MailError.invalidArgument(
                "id must be a message identifier from mail_messages_search, a bare row number, mid:<Message-ID>, or gid:<global_message_id>"
            )
        }
        return try await resolvedMessage(idText: id)
    }

    /// Adds the engine's `matches` count to a result object when a mid: or gid:
    /// reference named several rows.
    private func addingMatches(_ value: Value, matches: Int?) -> Value {
        guard let matches, var object = value.objectValue else { return value }
        object["matches"] = .int(matches)
        return .object(object)
    }

    /// Returns the mailbox identifier from a `mail_mailboxes_list` `@id` string.
    func mailboxID(from value: Value) throws -> Envelope.Mailbox.ID {
        guard let string = value.stringValue, let id = Envelope.Mailbox.ID(string) else {
            throw MailError.invalidArgument(
                "mailbox must be an @id string from mail_mailboxes_list, for example \"V10:12\"; do not use the url field."
            )
        }
        return id
    }

    // MARK: - Tier D Write Helpers

    /// Whether "Allow tools that make changes" is on for Mail.
    var areMailWritesEnabled: Bool {
        ServiceWrites.isEnabled(
            serviceID: serviceID,
            defaultValue: writesEnabledByDefault,
            defaults: .standard
        )
    }

    /// Throws unless Mail writes are on, so a tool called directly changes nothing while the setting is off.
    /// `Service.call` refuses the call first; this keeps the tools safe where they are called directly,
    /// as the Files tools do.
    func requireWritesEnabled() throws {
        guard areMailWritesEnabled else { throw WritesDisabledError(tool: "mail write") }
    }

    /// Returns a string-array argument: a recipient list (to/cc/bcc), bounded
    /// to the schema's 100 items and a sane per-address length. The schemas
    /// declare both caps, but the local call path never validates against the
    /// schema, so they are enforced here where every recipient list passes.
    func stringArrayArg(_ name: String, in arguments: [String: Value]) throws -> [String] {
        guard let items = try argument(name, in: arguments, as: \.arrayValue) else { return [] }
        guard items.count <= 100 else {
            throw MailError.invalidArgument("\(name) names \(items.count) addresses; a draft takes at most 100")
        }
        return try items.enumerated().map { index, item in
            guard let string = item.stringValue else {
                throw MailError.invalidArgument("\(name)[\(index)] has the wrong type")
            }
            guard string.count <= 1024 else {
                throw MailError.invalidArgument(
                    "\(name)[\(index)] is longer than 1024 characters; it is not an address"
                )
            }
            return string
        }
    }

    /// Returns the `ids` argument of a multi-message write: 1 to 100 message references, no duplicates.
    func messageIDsArg(in arguments: [String: Value]) throws -> [String] {
        guard let value = arguments["ids"], !value.isNull else {
            throw MailError.invalidArgument("ids is required: message @ids from mail_messages_search")
        }
        guard let items = value.arrayValue else {
            throw MailError.invalidArgument("ids must be an array of message identifiers")
        }
        guard (1 ... 100).contains(items.count) else {
            throw MailError.invalidArgument("ids must name 1 through 100 messages")
        }
        let ids = try items.enumerated().map { index, item -> String in
            guard let string = item.stringValue else {
                throw MailError.invalidArgument("ids[\(index)] has the wrong type")
            }
            return string
        }
        guard Set(ids).count == ids.count else {
            throw MailError.invalidArgument("ids names a message twice; give each message once")
        }
        return ids
    }

    /// Returns the optional per-message `expect` array, aligned with `ids`.
    ///
    /// Present with any other length — an empty list included — is refused:
    /// an empty list would read as no expectation and make the change unchecked.
    func expectationsArg(in arguments: [String: Value], count: Int) throws -> [MailExpectation]? {
        guard let value = arguments["expect"], !value.isNull else { return nil }
        guard let items = value.arrayValue else {
            throw MailError.invalidArgument("expect must be an array of objects, one per id")
        }
        guard items.count == count else {
            throw MailError.invalidArgument(
                "expect has \(items.count) entries for \(count) ids. Give one per id, in the same order, or leave expect out. Nothing was changed."
            )
        }
        return try items.map(MailExpectation.parse)
    }

    /// Returns the optional single `expect` object of a reply or forward.
    func expectationOneArg(in arguments: [String: Value]) throws -> MailExpectation? {
        guard let value = arguments["expect"], !value.isNull else { return nil }
        if let items = value.arrayValue {
            guard items.count == 1 else {
                throw MailError.invalidArgument("expect takes one object for this message")
            }
            return try MailExpectation.parse(items[0])
        }
        return try MailExpectation.parse(value)
    }

    /// Returns the optional `request_id` argument, validated as the engine validates it.
    func requestIDArg(in arguments: [String: Value]) throws -> String? {
        guard let value = try argument("request_id", in: arguments, as: \.stringValue) else { return nil }
        guard MailDraftRequestStore.isValidRequestID(value) else {
            throw MailError.invalidArgument("request_id takes 1 to 128 letters, digits, and . _ : -")
        }
        return value
    }

    /// Returns the `variables` object argument as strings, or nil when omitted.
    func variablesArg(in arguments: [String: Value]) throws -> [String: String]? {
        guard let value = arguments["variables"], !value.isNull else { return nil }
        guard let object = value.objectValue else {
            throw MailError.invalidArgument("variables must be an object of placeholder values")
        }
        guard object.count <= 50 else {
            throw MailError.invalidArgument("variables holds at most 50 values")
        }
        var variables: [String: String] = [:]
        for (key, item) in object {
            guard let string = item.stringValue else {
                throw MailError.invalidArgument("variables.\(key) must be a string")
            }
            variables[key] = string
        }
        return variables
    }

    /// Returns the inline `attachments` argument as decoded specs.
    func attachmentsArg(in arguments: [String: Value]) throws -> [MailAttachmentSpec] {
        guard let value = arguments["attachments"], !value.isNull else { return [] }
        guard let items = value.arrayValue else {
            throw MailError.invalidArgument("attachments must be an array of {name, content_base64} objects")
        }
        guard items.count <= MailDraftBuilder.maximumAttachments else {
            throw MailError.invalidArgument("a draft takes at most \(MailDraftBuilder.maximumAttachments) attachments")
        }
        // Refuse by encoded length before anything is decoded: the caps are
        // on decoded bytes (15 MiB a file, 18 MiB in all), and base64 inflates
        // by a third, so an over-cap payload is refused here instead of after
        // every attachment has been allocated.
        var encodedTotal = 0
        for item in items {
            if let object = item.objectValue,
                let encoded = (object["content_base64"] ?? object["contentBase64"])?.stringValue
            {
                encodedTotal += encoded.count
            }
        }
        guard encodedTotal <= MailDraftBuilder.maximumTotalBytes / 3 * 4 + 4 * items.count else {
            throw MailError.invalidArgument(
                "attachments total more than \(MailDraftBuilder.maximumTotalBytes) bytes encoded; a draft takes at most that much in all"
            )
        }
        return try items.enumerated().map { index, item in
            try MailAttachmentSpec.parse(item, index: index)
        }
    }

    /// The draft fields of `mail_draft_create`, before any template is applied.
    func draftFieldsArg(in arguments: [String: Value]) throws -> MailDraftFields {
        let templateName = try argument("template", in: arguments, as: \.stringValue)
        let variables = try variablesArg(in: arguments)
        if variables != nil, templateName == nil {
            throw MailError.invalidArgument("variables fills a template; name one with template")
        }
        var template: MailTemplate?
        if let templateName {
            template = try templateStore.load(templateName)
        }
        return MailDraftFields(
            to: try stringArrayArg("to", in: arguments),
            cc: try stringArrayArg("cc", in: arguments),
            bcc: try stringArrayArg("bcc", in: arguments),
            subject: try argument("subject", in: arguments, as: \.stringValue),
            body: try argument("body", in: arguments, as: \.stringValue),
            account: try argument("account", in: arguments, as: \.stringValue),
            template: template,
            templateName: templateName,
            variables: variables ?? [:],
            requestID: try requestIDArg(in: arguments)
        )
    }

    /// Loads the snapshots, mailbox rows, and account directory a message write
    /// needs using `MailIndexReader` (direct SQLite lookups for `@id`, row
    /// numbers, `mid:`, and `gid:`).
    private func loadWriteContext(tokens: [String]) async throws -> MailWriteContext {
        let references = try tokens.map(MailMessageReference.parse)
        let (mailboxes, directory) = try await withStore { store -> ([Envelope.Mailbox], MailAccountDirectory?) in
            let boxes = try await store.mailboxes()
            let (dir, _) = self.accountDirectory(mailboxes: boxes)
            return (boxes, dir)
        }
        let rows = mailboxes.map { MailMailboxSnapshot(mailbox: $0) }
        return try withMailIndex { reader, _ in
            let versionURL = reader.versionURL
            var snapshots: [MailMessageSnapshot] = []
            for reference in references {
                let ref: MailMessageRef
                let description: String
                switch reference {
                case .envelopeID(let identifier):
                    ref = .envelope(identifier)
                    description = identifier.description
                case .rowID(let rowID):
                    ref = .rowID(rowID)
                    description = "row \(rowID)"
                case .messageID(let header):
                    ref = .mid(header)
                    description = "Message-ID \(header)"
                case .globalID(let raw):
                    guard let parsed = MailMessageRef.parse(raw), case .gid = parsed else {
                        throw MailError.invalidArgument("\(raw) is not a valid gid:<n> reference")
                    }
                    ref = parsed
                    description = raw
                }
                let found: [MailIndexMessageRow]
                do {
                    found = try reader.rows(for: ref)
                } catch {
                    throw MailWriteError.messageNotFound(
                        "Could not look up \(description) in the local index (\(error.localizedDescription)). Nothing was changed."
                    )
                }
                if found.isEmpty {
                    throw MailWriteError.messageNotFound(
                        "No message matching \(description) in the local index. It may have moved or been deleted; search again with mail_messages_search. Nothing was changed."
                    )
                }
                guard found.count == 1, let row = found.first else {
                    throw MailWriteError.referenceAmbiguous(
                        "\(found.count) messages match \(description): \(found.map(\.idText).joined(separator: ", ")). Name the one you mean by its @id. Nothing was changed."
                    )
                }
                guard let mailboxRowID = row.mailboxRowID,
                    let mailboxRow = rows.first(where: { $0.rowID == mailboxRowID })
                else {
                    throw MailWriteError.messageNotFound(
                        "The home mailbox of \(row.idText) is not in the local index, so Mail cannot be asked for it precisely. Nothing was changed."
                    )
                }
                snapshots.append(
                    MailMessageSnapshot(
                        row: row,
                        mailboxRow: mailboxRow,
                        versionURL: versionURL
                    )
                )
            }
            return MailWriteContext(
                snapshots: snapshots,
                mailboxes: rows,
                versionURL: versionURL,
                accountDirectory: directory
            )
        }
    }

    /// Runs one multi-message write (archive, move, flag, mark read) end to end.
    func changeMessages(
        tokens: [String],
        action: MailChangeAction,
        account: String?,
        expectations: [MailExpectation]?
    ) async throws -> Value {
        let context = try await loadWriteContext(tokens: tokens)
        let reread: (MailMessageSnapshot) async -> Bool? = { snapshot in
            guard let identifier = Envelope.Message.Identifier(snapshot.envelopeID) else { return nil }
            do {
                let record = try await self.withStore { store in try await store.record(for: identifier) }
                return record.isRead
            } catch {
                return nil
            }
        }
        let scanDestination: (MailMessageSnapshot, MailDestination) async -> String? = { snapshot, destination in
            await self.destinationMessageID(snapshot: snapshot, destination: destination)
        }
        return try await MailMessageWrites.change(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            context: context,
            action: action,
            accountToken: account,
            expectations: expectations,
            rereadIsRead: reread,
            scanDestination: scanDestination
        )
    }

    /// Finds a moved message's new @id in its destination mailbox, best effort:
    /// the destination is scanned (at most `MailStoreScan.cap` messages) for the
    /// same Message-ID, sender, subject, and received second.
    private func destinationMessageID(snapshot: MailMessageSnapshot, destination: MailDestination) async -> String? {
        guard let mailboxID = Envelope.Mailbox.ID("\(snapshot.store):\(destination.mailboxRowID)") else { return nil }
        return try? await withStore({ store in
            var request = Envelope.Message.FetchRequest(mailboxID: mailboxID, limit: maximumLimit)
            var scanned = 0
            while scanned < MailStoreScan.cap {
                let page = try await store.search(request)
                scanned += page.records.count
                for message in page.records where message.id.description != snapshot.envelopeID {
                    let sameHeader: Bool
                    if let expected = snapshot.messageID, MailMessageID.looksLikeHeader(expected),
                        let found = message.messageID
                    {
                        sameHeader = MailMessageID.normalized(found) == MailMessageID.normalized(expected)
                    } else {
                        sameHeader = true
                    }
                    if sameHeader, message.subject == snapshot.subject, message.sender == snapshot.sender,
                        abs(message.date.timeIntervalSince(snapshot.date)) <= 1
                    {
                        return message.id.description
                    }
                }
                guard let cursor = page.nextCursor, !page.records.isEmpty else { return nil }
                request.cursor = cursor
            }
            return nil
        })
    }

    /// The best-effort @id of a just-saved draft: the newest message in a Drafts-role
    /// mailbox with this subject, received at or after `since` (minus slack), within
    /// the scan cap. A pre-existing draft with the same subject can be mistaken for
    /// the new one, so callers report this as a find, not a proof.
    private func draftMessageID(subject: String, since: Date) async -> String? {
        try? await withStore({ store in
            let mailboxes = try await store.mailboxes()
            let roles = MailViews.rolesByMailboxRowID(mailboxes.map { ($0.id.rowID, $0.role) })
            var request = Envelope.Message.FetchRequest(subject: subject, limit: maximumLimit)
            request.startDate = since.addingTimeInterval(-120)
            var scanned = 0
            while scanned < MailStoreScan.cap {
                let page = try await store.search(request)
                scanned += page.records.count
                for message in page.records where roles[message.id.mailboxID] == .drafts {
                    return message.id.description
                }
                guard let cursor = page.nextCursor, !page.records.isEmpty else { return nil }
                request.cursor = cursor
            }
            return nil
        })
    }

    /// Runs `mail_draft_create` end to end.
    func createDraft(request: MailDraftFields, attachments: [MailAttachmentSpec]) async throws -> Value {
        let since = Date()
        let findDraft: (String, Date) async -> String? = { subject, _ in
            await self.draftMessageID(subject: subject, since: since)
        }
        return try await MailDraftWrites.create(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            fields: request,
            attachments: attachments,
            stagingDirectory: stagingDirectory,
            requestStore: draftRequestStore,
            findDraftID: findDraft
        )
    }

    /// Runs `mail_reply_draft` end to end.
    func replyDraft(id: String, arguments: [String: Value]) async throws -> Value {
        let context = try await loadWriteContext(tokens: [id])
        let snapshot = context.snapshots[0]
        guard let identifier = Envelope.Message.Identifier(snapshot.envelopeID) else {
            throw MailError.invalidArgument("id must be an identifier from mail_messages_search")
        }
        let content = try await self.content(of: identifier)
        let since = Date()
        return try await MailDraftWrites.reply(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            context: context,
            snapshot: snapshot,
            source: MailSourceContent(content: content),
            body: try argument("body", in: arguments, as: \.stringValue),
            replyAll: try argument("all", in: arguments, as: \.boolValue) ?? false,
            cc: try stringArrayArg("cc", in: arguments),
            bcc: try stringArrayArg("bcc", in: arguments),
            attachments: try attachmentsArg(in: arguments),
            accountToken: try argument("account", in: arguments, as: \.stringValue),
            requestID: try requestIDArg(in: arguments),
            expectation: try expectationOneArg(in: arguments),
            stagingDirectory: stagingDirectory,
            requestStore: draftRequestStore,
            findDraftID: { subject, _ in await self.draftMessageID(subject: subject, since: since) }
        )
    }

    /// Runs `mail_forward_draft` end to end.
    func forwardDraft(id: String, arguments: [String: Value]) async throws -> Value {
        let context = try await loadWriteContext(tokens: [id])
        let snapshot = context.snapshots[0]
        guard let identifier = Envelope.Message.Identifier(snapshot.envelopeID) else {
            throw MailError.invalidArgument("id must be an identifier from mail_messages_search")
        }
        let (content, parts) = try await withStore { store in
            let loaded = await self.loadedMessageParts(of: identifier, using: store)
            guard let content = loaded.content else {
                throw MailError.messageContentUnavailable
            }
            return (content, loaded.parts)
        }
        let attachmentLoad:
            (
                hasEntries: Bool,
                attachments: [MailDecodedAttachment],
                reasons: [String: String],
                names: [String]
            ) =
                (try? withMailIndex { reader, _ in
                    guard let row = try reader.row(forRowID: snapshot.rowID) else {
                        return (false, [], [:], [])
                    }
                    let entries = try self.attachmentEntries(reader: reader, row: row, parts: parts)
                    guard !entries.isEmpty else { return (false, [], [:], []) }
                    var originalAttachments: [MailDecodedAttachment] = []
                    var originalAttachmentReasons: [String: String] = [:]
                    var attachmentNames: [String] = []
                    var totalBytes = 0
                    for (index, entry) in entries.enumerated() {
                        let rawName = entry.name ?? "attachment \(index + 1)"
                        attachmentNames.append(rawName)
                        guard entry.downloaded, !entry.stub else {
                            originalAttachmentReasons[rawName] =
                                "This attachment is not downloaded locally, so it could not be re-attached."
                            continue
                        }
                        let bytes: Data?
                        if let diskPath = entry.path {
                            let loaded = MailAttachments.boundedData(
                                diskPath,
                                maxBytes: MailDraftBuilder.maximumFileBytes
                            )
                            if let tooLarge = loaded.tooLargeSize {
                                originalAttachmentReasons[rawName] =
                                    "This attachment is \(tooLarge) bytes, over the \(MailDraftBuilder.maximumFileBytes)-byte per-attachment limit."
                                continue
                            }
                            bytes = loaded.data
                        } else if let part = entry.part {
                            if part.payloadCount > MailDraftBuilder.maximumFileBytes {
                                originalAttachmentReasons[rawName] =
                                    "This attachment is \(part.payloadCount) bytes, over the \(MailDraftBuilder.maximumFileBytes)-byte per-attachment limit."
                                continue
                            }
                            let payload = part.payload
                            if payload.count > MailDraftBuilder.maximumFileBytes {
                                originalAttachmentReasons[rawName] =
                                    "This attachment is \(payload.count) bytes, over the \(MailDraftBuilder.maximumFileBytes)-byte per-attachment limit."
                                continue
                            }
                            bytes = payload
                        } else {
                            bytes = nil
                        }
                        guard let data = bytes, !data.isEmpty else {
                            originalAttachmentReasons[rawName] =
                                "The local attachment bytes could not be read, so it could not be re-attached."
                            continue
                        }
                        if totalBytes + data.count > MailDraftBuilder.maximumTotalBytes {
                            originalAttachmentReasons[rawName] =
                                "Re-attaching this file would exceed the \(MailDraftBuilder.maximumTotalBytes)-byte total attachment limit."
                            continue
                        }
                        let safeName = MailDraftBuilder.safeName(rawName)
                        totalBytes += data.count
                        originalAttachments.append(
                            MailDecodedAttachment(
                                name: safeName,
                                data: data,
                                sha256: MailDigest.sha256Hex(data),
                                sourceName: rawName
                            )
                        )
                    }
                    return (true, originalAttachments, originalAttachmentReasons, attachmentNames)
                }) ?? (false, [], [:], [])
        let source =
            !attachmentLoad.hasEntries
            ? MailSourceContent(content: content)
            : MailSourceContent(
                headers: content.headers.map { (name: $0.name, value: $0.value) },
                body: content.body,
                attachmentNames: attachmentLoad.names,
                originalAttachments: attachmentLoad.attachments,
                originalAttachmentReasons: attachmentLoad.reasons
            )
        let since = Date()
        return try await MailDraftWrites.forward(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            context: context,
            snapshot: snapshot,
            source: source,
            to: try stringArrayArg("to", in: arguments),
            cc: try stringArrayArg("cc", in: arguments),
            bcc: try stringArrayArg("bcc", in: arguments),
            body: try argument("body", in: arguments, as: \.stringValue),
            attachments: try attachmentsArg(in: arguments),
            accountToken: try argument("account", in: arguments, as: \.stringValue),
            requestID: try requestIDArg(in: arguments),
            expectation: try expectationOneArg(in: arguments),
            stagingDirectory: stagingDirectory,
            requestStore: draftRequestStore,
            findDraftID: { subject, _ in await self.draftMessageID(subject: subject, since: since) }
        )
    }

    /// Turns a rule on or off through Apple Mail scripting, and reads the state
    /// back; see `mail_rule_set_enabled`.
    func setRuleEnabled(name: String, enabled: Bool) async throws -> Value {
        try await MailRuleToggle.setEnabled(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            name: name,
            enabled: enabled
        )
    }

    /// Shows one message in Apple Mail (`mail_messages_open`), end to end.
    func openMessage(id: String) async throws -> Value {
        let context = try await loadWriteContext(tokens: [id])
        return try await MailMessageWrites.open(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            context: context
        )
    }

    // MARK: - Database Access

    private var canAccessDatabase: Bool {
        // Status checks must not join Mail's SQLite locking protocol.
        // Schema and journal checks belong to explicit read requests.
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)
            return try withSecurityScopedAccess(root) { root in
                if isStale {
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                let location = try store(for: root).location()
                return FileManager.default.isReadableFile(atPath: location.indexURL.path)
            }
        } catch {
            return false
        }
    }

    /// Returns the store for a Mail folder URL,
    /// and replaces the current store when the URL changes.
    ///
    /// Envelope recommends a store created from the URL resolved from the bookmark.
    private func store(for root: URL) -> Envelope.Store {
        currentStore.withLock { current in
            if let current, current.root == root {
                return current
            }
            let store = Envelope.Store(root: root)
            current = store
            return store
        }
    }

    /// Runs an operation on the store inside the grant for the bookmarked folder,
    /// or at the default path when nothing is bookmarked.
    private func withStore<T>(_ operation: (Envelope.Store) async throws -> T) async throws -> T {
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)

            // Each store call finishes its database and file work before it returns,
            // so the grant must stay open until the operation returns.
            return try await withSecurityScopedAccess(root) { root in
                if isStale {
                    log.debug("Renewing the stale Mail folder bookmark")
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                return try await operation(store(for: root))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MailToolError(underlying: error)
        }
    }

    /// Runs an operation on the direct index reader inside the grant.
    ///
    /// The reader opens the same Envelope Index file the store resolves,
    /// read-only, and closes it before the grant ends. Columns Envelope does
    /// not expose (flagged, urgent, conversation, categories, summaries,
    /// attachments) are read here directly from the index tables.
    private func withMailIndex<T>(
        _ operation: (MailIndexReader, Envelope.Store) throws -> T
    ) throws -> T {
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)
            return try withSecurityScopedAccess(root) { root in
                if isStale {
                    log.debug("Renewing the stale Mail folder bookmark")
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                let store = self.store(for: root)
                let location = try store.location()
                let reader = try MailIndexReader(indexURL: location.indexURL)
                defer { reader.close() }
                return try operation(reader, store)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MailToolError(underlying: error)
        }
    }

    private func withMailIndex<T>(
        _ operation: (MailIndexReader, Envelope.Store) async throws -> T
    ) async throws -> T {
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)
            return try await withSecurityScopedAccess(root) { root in
                if isStale {
                    log.debug("Renewing the stale Mail folder bookmark")
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                let store = self.store(for: root)
                let location = try store.location()
                let reader = try MailIndexReader(indexURL: location.indexURL)
                defer { reader.close() }
                return try await operation(reader, store)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MailToolError(underlying: error)
        }
    }

    /// Runs an operation on the Mail data directory inside the grant.
    ///
    /// Mail keeps its property lists in `V10/MailData` when that folder
    /// exists and in the store folder otherwise, which is the engine's
    /// `mail_data_dir` rule over the store the bookmark names.
    private func withMailData<T>(_ operation: (URL) throws -> T) throws -> T {
        do {
            let (root, isStale) = try resolveBookmarkURL() ?? (mailDirectoryURL, false)
            return try withSecurityScopedAccess(root) { root in
                if isStale {
                    log.debug("Renewing the stale Mail folder bookmark")
                    directoryGrant.renewIfStale(root, isStale: isStale)
                }
                return try operation(mailDataURL(for: root))
            }
        } catch {
            throw MailToolError(underlying: error)
        }
    }

    /// The Mail data directory under a scoped Mail folder.
    private func mailDataURL(for root: URL) -> URL {
        let versionURL =
            (try? store(for: root).location().versionURL) ?? root.appendingPathComponent("V10")
        let mailData = versionURL.appendingPathComponent("MailData")
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: mailData.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return mailData
        }
        return versionURL
    }

    /// Reads one property list, or nil when it is absent or unreadable.
    /// Reading never writes.
    private func readPlist(at url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil)
    }

    /// Returns the bookmarked Mail folder, or nil when no bookmark is stored.
    /// A stale bookmark is renewed in its own access level: a read-only grant
    /// stays read-only (and keeps reading), a read-write grant stays read-write.
    /// Resolution options are the same for both levels; the bookmark data
    /// itself encodes which scope it opens.
    private func resolveBookmarkURL() throws -> (URL, Bool)? {
        guard directoryGrant.hasGrant else {
            return nil
        }

        do {
            return try directoryGrant.resolvedURL()
        } catch {
            log.error("Failed to resolve the Mail folder bookmark: \(error.localizedDescription)")
            throw MailError.accessExpired
        }
    }

    /// Runs an operation inside the security scope of a URL.
    /// URLs without a scope, such as the default path, run the operation as they are.
    private func withSecurityScopedAccess<T>(_ url: URL, _ operation: (URL) throws -> T) rethrows -> T {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return try operation(url)
    }

    private func withSecurityScopedAccess<T>(
        _ url: URL,
        _ operation: (URL) async throws -> T
    ) async rethrows -> T {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return try await operation(url)
    }

    /// Stores a read-only security-scoped bookmark for the Mail folder.
    private func storeBookmark(for url: URL) throws {
        try directoryGrant.storeGrant(for: url, accessLevel: .readOnly)
        log.debug("Successfully created and stored read-only bookmark")
    }

    // MARK: - UI

    /// Returns the selected Mail folder, or nil when the user dismisses the panel.
    @MainActor
    private func showFolderPicker() -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message =
            "Select ~/Library/Mail to grant read-only access to local mail. If access is canceled or denied, composition stays available."
        openPanel.prompt = "Grant Access"
        openPanel.directoryURL = mailDirectoryURL.deletingLastPathComponent()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.showsHiddenFiles = true

        guard openPanel.runModal() == .OK, let url = openPanel.url else {
            return nil
        }
        guard isMailDirectory(url) else {
            showAlert(
                title: "Select ~/Library/Mail to enable reading",
                message: "Other folders and exported mail are unsupported. Composition remains available."
            )
            return nil
        }

        return url
    }

    @MainActor
    private func showAlert(title: String, message: String) {
        guard !ToolCallContext.isClientCall else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func isMailDirectory(_ url: URL) -> Bool {
        return url.resolvingSymlinksInPath().path == mailDirectoryURL.resolvingSymlinksInPath().path
    }

    // NSOpenSavePanelDelegate method to constrain the selection to the Mail folder
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        return isMailDirectory(url)
    }
}
