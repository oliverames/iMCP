import AppKit
import CryptoKit
import Foundation
import Envelope
import JSONSchema
import OSLog

// Parts of this file are ported from MailCTL by Federico Viticci (MIT licensed):
// the mailbox-role heuristic table (engine/accounts.py), the body URL
// extraction (engine/emlx.py), the plist decoders (engine/plists.py), the
// Remind Me join (engine/intelligence.py), and the List-Unsubscribe parsing
// (engine/unsubscribe.py). Each port says so again where it lands.

private let log = Logger.service("mail")
private let defaultMailDirectoryURL = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Mail")
private let mailDirectoryBookmarkKey = "me.mattt.iMCP.mailDirectoryBookmark"
private let defaultLimit = 30
private let maximumLimit = 100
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

    /// Creates a service for a Mail folder.
    /// - Parameter mailDirectoryURL: The Mail folder to read when no folder is bookmarked.
    ///   The default is `~/Library/Mail`.
    /// - Parameter scriptRunner: The Mail scripting runner for Tier D writes.
    ///   The live runner drives Mail.app; tests pass a fake.
    init(
        mailDirectoryURL: URL? = nil,
        scriptRunner: any MailScriptRunning = AppleMailScriptRunner()
    ) {
        self.mailDirectoryURL = mailDirectoryURL ?? defaultMailDirectoryURL
        self.scriptRunner = scriptRunner
        self.draftRequestStore = MailDraftRequestStore()
        self.templateStore = MailTemplateStore()
        self.stagingDirectory = MailWritePaths.stagingDirectory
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

    /// The engine's write tools are new, so they start off.
    /// A build without the engine keeps `mail_compose` on, as it was.
    var writesEnabledByDefault: Bool {
        !EngineCatalog.shared.isBundled(EngineCatalog.mailEngine)
    }

    var tools: [Tool] {
        // `return` turns off the protocol's result builder.
        return builtInTools + EngineCatalog.shared.tools(for: EngineCatalog.mailEngine)
    }

    @ToolBuilder private var builtInTools: [Tool] {
        Tool(
            name: "mail_mailboxes_list",
            description:
                "List mailboxes in the local Mail index. Use each @id as the mailbox search filter. Account email is included when available. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mailboxes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }

            log.debug("Successfully listed \(mailboxes.count) mailboxes")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(mailboxes.map(\.value)),
            ]
        }

        Tool(
            name: "mail_status",
            description:
                "Report how native Mail reading stands, without reading any message: whether the Mail index is readable, the store name, the mailbox count when the index reads, and which native features (mailbox list, search views, message read, headers, body, links, attachment list, accounts, stats, rules, signatures, smart mailboxes, Remind Me, unsubscribe info, compose, writes) are available, with a reason for each that is not. This is iMCP+'s own answer to the engine's doctor and capabilities tools, which it replaces. Native Mail writes run through Apple Mail scripting under Mail's \"Allow tools that make changes\" setting and the macOS Automation permission; the features the Envelope index does not expose (flagged, urgent, follow-up, categories, generated summaries) say so.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Status",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            var storeName: String?
            var indexPresent = false
            do {
                let root = try self.resolveBookmarkURL() ?? self.mailDirectoryURL
                let location = try self.withSecurityScopedAccess(root) { root in
                    try self.store(for: root).location()
                }
                indexPresent = FileManager.default.fileExists(atPath: location.indexURL.path)
                storeName = location.versionURL.lastPathComponent
            } catch {
                log.debug("Mail status could not locate the store: \(error.localizedDescription)")
            }
            let readable = self.canAccessDatabase
            var mailboxCount: Int?
            if readable {
                mailboxCount = try? await self.withStore { store in try await store.mailboxes().count }
            }
            return MailStatus.report(
                readable: readable,
                indexPresent: indexPresent,
                storeName: storeName,
                mailboxCount: mailboxCount
            )
        }

        Tool(
            name: "mail_accounts_list",
            description:
                "List the Mail accounts the local index names, derived from mail_mailboxes_list: each account's @id and email address when the index records one, and how many mailboxes it owns. Account names, types and special-mailbox settings are not in the Envelope index. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mail Accounts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }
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
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(accounts.map(\.value)),
            ]
        }

        Tool(
            name: "mail_store_stats",
            description:
                "Counts the local Mail index can answer exactly: indexed messages in the whole store and per mailbox, mailbox and account counts, and each mailbox's guessed role. Unread, flagged, urgent, follow-up and category counts are not exposed by the Envelope index and are reported as unavailable, never estimated. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mail Store Stats",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }
            var countsByMailboxID: [String: Int] = [:]
            for mailbox in mailboxes {
                if let result = try? await self.withStore({ store in
                    try await store.search(Envelope.Message.FetchRequest(mailboxID: mailbox.id, limit: 1))
                }), let count = result.indexedMessageCount {
                    countsByMailboxID[mailbox.id.description] = count
                }
            }
            var totalCount: Int?
            if let result = try? await self.withStore({ store in
                try await store.search(Envelope.Message.FetchRequest(limit: 1))
            }) {
                totalCount = result.indexedMessageCount
            }
            let accountIDs = Set(mailboxes.compactMap { $0.account?.id })
            return MailStoreStats.value(
                indexedMessageCount: totalCount,
                mailboxes: mailboxes.map { mailbox in
                    MailStoreStats.MailboxRow(
                        id: mailbox.id.description,
                        name: mailbox.name,
                        role: mailbox.role,
                        indexedMessageCount: countsByMailboxID[mailbox.id.description] ?? nil
                    )
                },
                accountCount: accountIDs.count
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
        ) { _ in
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
        ) { arguments in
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
        ) { _ in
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
                "List Remind Me items from the remindMe property list in the scoped Mail folder, joined to index messages by their message_id hash when the index names one: each item has its reminder date, display date, the Message-ID Mail recorded, and the joined message when one is found. The join scans up to 5000 newest messages (join.scanned and join.exhaustive say how far it got), because Envelope cannot look a message up by message_id. The read_later_date union the engine adds is not exposed by the Envelope index and is reported under unavailable, never estimated. account, mailbox, unread and since keep only joined items that match, as the engine keeps only joined items under those filters; all_mailboxes is accepted and changes nothing, because Remind Me items are already cross-mailbox. sort accepts received only; sent and display are refused because Envelope exposes no sent or display date. fields accepts minimal, standard and full for the joined message. This is iMCP+'s own answer to the engine's mail_remind_me tool, which it replaces; the name carries _list because mail_remind_me is the engine name. Requires folder access.",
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
        ) { arguments in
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
            // Envelope cannot look a message up by message_id, so the join
            // scans newest first until every hash is found or the scan cap stops it.
            let scan = try await self.withStore { store in
                try await MailRemindMeScan.scan(
                    store: store,
                    wantedHashes: Set(entries.map(\.hashKey))
                )
            }
            let joined = MailRemindMe.join(
                entries: entries,
                messages: scan.messages,
                fields: options.fields,
                mailboxRowIDs: scope.mailboxRowIDs,
                unreadOnly: options.unreadOnly,
                since: options.since
            )
            let page = Array(joined.items.dropFirst(options.offset).prefix(options.limit))
            log.debug("Listed \(page.count) Remind Me items (\(joined.joinedCount) joined)")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(page),
                "count": .int(joined.items.count),
                "offset": .int(options.offset),
                "limit": .int(options.limit),
                "join": [
                    "joined": .int(joined.joinedCount),
                    "unmatched": .int(joined.items.count - joined.joinedCount),
                    "scanned": .int(scan.scannedCount),
                    "exhaustive": .bool(scan.exhaustive),
                    "description": .string(
                        "Messages were matched by scanning the index newest first, at most \(MailRemindMeScan.maximumScanned) messages, because Envelope cannot look a message up by message_id."
                    ),
                ],
                "unavailable": [
                    "readLaterDate": .string(
                        "The Envelope index does not expose message_global_data.read_later_date, so items Mail keeps only there are not listed."
                    )
                ],
            ]
        }

        Tool(
            name: "mail_messages_search",
            description:
                "Search local sender and subject metadata. Filters combine with AND; newest first by received date. To get the next page, pass nextCursor as cursor with the same filters. Does not search bodies or download messages. Sync status is unknown; empty results do not prove the server mailbox is empty. view picks a named list: recent (every mailbox, the default), unread, inbox (mailboxes guessed to be the inbox), or drafts (mailboxes guessed to be drafts). The inbox and drafts guesses use the mailbox name, so a custom-named inbox or drafts mailbox is missed; those views scan to fill the page and report no scope count. The engine's recent and unread list arguments are accepted here: account (an @id or email from mail_accounts_list; account names are not in the Envelope index), mailbox (an @id, a role, a name, or a url substring, resolved over mail_mailboxes_list), all_mailboxes (with inbox or drafts, searches every mailbox instead of the guessed role; recent and unread are already cross-mailbox), unread, since (received at or after YYYY-MM-DD local time or an ISO 8601 date), offset (skips matching rows by walking cursor pages), limit up to 500, and fields (minimal drops the mailbox field; standard is the usual row; full adds messageID and mailboxURL). sort accepts received only: sent and display are refused because the Envelope index exposes only the received date, and threads=true is refused because Envelope has no conversation_id to group by. When mailbox or account matches several mailboxes, the search filters on each message's home mailbox; label-only membership in a matched mailbox is not matched in that case. Rows tie-break by row identifier descending; the engine ties-break ascending.",
            inputSchema: .object(
                properties: [
                    "view": .string(
                        description:
                            "Named list: recent (default), unread, inbox, or drafts. unread refuses an isRead of true; inbox and drafts match mailboxes by their guessed role",
                        enum: ["recent", "unread", "inbox", "drafts"]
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
                            "Refused when true: the Envelope index has no conversation_id to group by. Omit it or pass false."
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
        ) { arguments in
            log.debug("Starting mail search with arguments: \(arguments)")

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
                    "threads is refused: the Envelope index has no conversation_id to group by, so grouping here would invent conversations. Omit threads or pass false."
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
                "Read local MIME content by a returned message identifier. HTML is returned as labeled data; remote content is never loaded. Attachments are listed without their content; isStoredSeparately marks parts that Mail keeps outside the message file. maxChars cuts the text after that many characters and adds truncated.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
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
            let identifier = try self.messageIdentifier(in: arguments)
            let maxChars = try self.maxChars(in: arguments)

            // The store closes its database connection before it reads the message file.
            let content = try await self.content(of: identifier)
            return content.value(for: identifier, maxChars: maxChars)
        }

        Tool(
            name: "mail_messages_headers",
            description:
                "The decoded headers of one message, in source order, duplicates kept. Values have RFC 2047 encoded words decoded and folded lines joined. The raw header block is not available from the Envelope index. Requires folder access.",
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
                title: "Read Mail Headers",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let identifier = try self.messageIdentifier(in: arguments)
            let content = try await self.content(of: identifier)
            return [
                "@id": .string(identifier.description),
                "headers": .array(content.headers.map { ["name": .string($0.name), "value": .string($0.value)] }),
            ]
        }

        Tool(
            name: "mail_messages_body",
            description:
                "The decoded body text of one message: the plain-text body when Mail has one, else the HTML source. There is no way to ask for the HTML body when a plain-text body exists. maxChars cuts the text after that many characters. Requires folder access.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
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
                title: "Read Mail Body",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments -> Value in
            let identifier = try self.messageIdentifier(in: arguments)
            let maxChars = try self.maxChars(in: arguments)
            let content = try await self.content(of: identifier)
            let body = MailTextTruncation.truncated(content.body, maxChars: maxChars)
            return [
                "@id": .string(identifier.description),
                "text": .string(body.text),
                "encodingFormat": .string(content.mediaType),
                "truncated": .bool(body.truncated),
            ]
        }

        Tool(
            name: "mail_messages_links",
            description:
                "The web addresses found in one message's decoded body, in order, duplicates removed, at most 100. For an HTML-only message the addresses are read from the HTML source. Rich links Mail keeps in its index are not in the Envelope index. Requires folder access.",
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
            let identifier = try self.messageIdentifier(in: arguments)
            let content = try await self.content(of: identifier)
            return [
                "@id": .string(identifier.description),
                "links": .array(
                    MailLinks.urls(in: content.body).map { ["source": .string("body"), "url": .string($0)] }
                ),
            ]
        }

        Tool(
            name: "mail_messages_attachments",
            description:
                "The attachments of one message as the Envelope index reads them: name, media type, and whether Mail stores the part outside the message file. index is the attachment's position in this list, not a part Mail assigns. Attachment bytes, sizes and download state are not in the Envelope index. Requires folder access.",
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
            let identifier = try self.messageIdentifier(in: arguments)
            let content = try await self.content(of: identifier)
            return [
                "@id": .string(identifier.description),
                "attachment": .array(
                    content.attachments.enumerated().map { index, attachment in
                        [
                            "index": .int(index),
                            "name": attachment.filename.map(Value.string) ?? .null,
                            "encodingFormat": .string(attachment.mediaType),
                            "isStoredSeparately": .bool(attachment.isStoredSeparately),
                        ]
                    }
                ),
            ]
        }

        Tool(
            name: "mail_messages_unsubscribe_info",
            description:
                "The unsubscribe read side for one message: the List-Unsubscribe targets parsed from its headers (mailto and http, in order, duplicates removed), whether List-Unsubscribe-Post asks for one-click unsubscribe, and the accept/ignore decision Mail recorded in listUnsubscribeInfo.plist for the message's List-Id or sender. The index's unsubscribe_type bitmask is not exposed by Envelope, so type reports code null with present false and says so under unavailable; targets still come from the headers themselves. This is iMCP+'s own answer to the engine's mail_unsubscribe_info tool, which it replaces; the name follows mail_messages_* because mail_unsubscribe_info is the engine name. Requires folder access.",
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
            let identifier = try self.messageIdentifier(in: arguments)
            let content = try await self.content(of: identifier)
            let headers = content.headers.map { (name: $0.name, value: $0.value) }
            let plist = try self.withMailData { mailData in
                self.readPlist(at: mailData.appendingPathComponent(MailPlists.listUnsubscribeInfoName))
            }
            let decisions = MailUnsubscribe.decodeDecisions(plist: plist)
            return MailUnsubscribe.infoValue(
                id: identifier.description,
                headers: headers,
                decisions: decisions
            )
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
                "Turn one Mail rule on or off by its exact name, as mail_rules_list prints it, and read the state back. Refused when no rule or two rules share the name. The change is written to RulesActiveState.plist in the scoped Mail folder (the same file mail_rules_list reads), preserving its stored form, by replacing the file atomically in its own folder. Known limit: the stored Mail folder grant is read-only, and Mail owns that file, so while the grant stays read-only this tool refuses precisely instead of half-writing; nothing is changed by a refusal.",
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
            return try self.setRuleEnabled(name: name, enabled: enabled)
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
        ) { arguments in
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

    /// Returns the message identifier argument, or throws if it is missing or malformed.
    private func messageIdentifier(in arguments: [String: Value]) throws -> Envelope.Message.Identifier {
        guard let id = try argument("id", in: arguments, as: \.stringValue),
            let identifier = Envelope.Message.Identifier(id)
        else {
            throw MailError.invalidArgument("id must be an identifier from mail_messages_search")
        }
        return identifier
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

    /// Returns a string-array argument.
    func stringArrayArg(_ name: String, in arguments: [String: Value]) throws -> [String] {
        guard let items = try argument(name, in: arguments, as: \.arrayValue) else { return [] }
        return try items.enumerated().map { index, item in
            guard let string = item.stringValue else {
                throw MailError.invalidArgument("\(name)[\(index)] has the wrong type")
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

    /// Loads the snapshots and mailbox rows a message write needs, in one store pass.
    ///
    /// A `mid:` reference resolves by scanning the index newest first (at most
    /// `MailWriteScanCap` messages) for its `message_id` column, because Envelope
    /// cannot look a message up by it; a bare row number scans the same way.
    /// `gid:` is refused before anything is read: Envelope does not expose the
    /// global message id the engine's `gid:` names.
    private func loadWriteContext(tokens: [String]) async throws -> MailWriteContext {
        let references = try tokens.map(MailMessageReference.parse)
        return try await withStore { store in
            let versionURL = try store.location().versionURL
            let mailboxes = try await store.mailboxes()
            let rows = mailboxes.map { MailMailboxSnapshot(mailbox: $0) }
            var snapshots: [MailMessageSnapshot] = []
            for reference in references {
                let message: Envelope.Message
                switch reference {
                case .envelopeID(let identifier):
                    do {
                        message = try await store.record(for: identifier)
                    } catch {
                        throw MailWriteError.messageNotFound(
                            "No message \(identifier.description) in the local index. It may have moved or been deleted; search again with mail_messages_search. Nothing was changed."
                        )
                    }
                case .rowID(let rowID):
                    let found = try await MailStoreScan.messages(
                        store: store,
                        matching: { $0.id.rowID == rowID }
                    )
                    guard let only = found.first, found.count == 1 else {
                        throw MailWriteError.messageNotFound(
                            "No message with row number \(rowID) in the first \(MailStoreScan.cap) indexed messages. Read it with mail_messages_search and pass its @id. Nothing was changed."
                        )
                    }
                    message = only
                case .messageID(let header):
                    let found = try await MailStoreScan.messages(store: store) { message in
                        message.messageID.map { MailMessageID.normalized($0) } == MailMessageID.normalized(header)
                    }
                    if found.isEmpty {
                        throw MailWriteError.messageNotFound(
                            "No message carries Message-ID \(header) in the first \(MailStoreScan.cap) indexed messages. Nothing was changed."
                        )
                    }
                    guard found.count == 1 else {
                        throw MailWriteError.referenceAmbiguous(
                            "\(found.count) messages carry Message-ID \(header): \(found.map(\.id.description).joined(separator: ", ")). Name the one you mean by its @id. Nothing was changed."
                        )
                    }
                    message = found[0]
                case .globalID:
                    throw MailWriteError.globalIDUnsupported
                }
                guard let mailboxRow = rows.first(where: { $0.rowID == message.id.mailboxID }) else {
                    throw MailWriteError.messageNotFound(
                        "The home mailbox of \(message.id.description) is not in the local index, so Mail cannot be asked for it precisely. Nothing was changed."
                    )
                }
                snapshots.append(
                    MailMessageSnapshot(
                        message: message,
                        mailboxRow: mailboxRow,
                        versionURL: versionURL
                    )
                )
            }
            return MailWriteContext(snapshots: snapshots, mailboxes: rows, versionURL: versionURL)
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
        let findDraft: (String, Date) async -> String? = { _, _ in
            await self.draftMessageID(subject: request.subject ?? "", since: since)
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
        let content = try await self.content(of: identifier)
        let since = Date()
        return try await MailDraftWrites.forward(
            runner: scriptRunner,
            writesEnabled: areMailWritesEnabled,
            context: context,
            snapshot: snapshot,
            source: MailSourceContent(content: content),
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

    /// Turns a rule on or off in RulesActiveState.plist, inside the scoped grant,
    /// and reads the state back. See `mail_rule_set_enabled` for the grant limit.
    func setRuleEnabled(name: String, enabled: Bool) throws -> Value {
        try withMailData { mailData in
            let syncedURL = mailData.appendingPathComponent(MailPlists.syncedRulesName)
            let unsyncedURL = mailData.appendingPathComponent(MailPlists.unsyncedRulesName)
            let activeURL = mailData.appendingPathComponent(MailPlists.rulesActiveStateName)
            let synced = readPlist(at: syncedURL)
            let unsynced = readPlist(at: unsyncedURL)
            let active = readPlist(at: activeURL)
            let rules = MailPlists.rules(synced: synced, unsynced: unsynced, active: active)
            let matches = rules.filter { $0.objectValue?["name"] == .string(name) }
            guard let match = matches.first else {
                throw MailWriteError.ruleNotFound("There is no rule called \(name). Nothing was changed.")
            }
            guard matches.count == 1 else {
                throw MailWriteError.ruleAmbiguous(
                    "\(matches.count) rules are called \(name). Mail cannot tell them apart by name here, so nothing was changed."
                )
            }
            guard let ruleID = MailRuleToggle.keyString(match.objectValue?["id"]) else {
                throw MailWriteError.ruleNotFound(
                    "The rule \(name) has no id in its stored form, so its state cannot be set precisely. Nothing was changed."
                )
            }
            try MailRuleToggle.apply(
                activePlist: active,
                activeURL: activeURL,
                ruleID: ruleID,
                enabled: enabled,
                isWritable: FileManager.default.isWritableFile(atPath: activeURL.path)
            )
            let after = readPlist(at: activeURL)
            let decoded = MailPlists.rules(synced: synced, unsynced: unsynced, active: after)
            let verified =
                decoded.first { MailRuleToggle.keyString($0.objectValue?["id"]) == ruleID }?
                .objectValue?["active"] == .bool(enabled)
            return [
                "status": .string(verified == true ? "ok" : "partial"),
                "rule": ["name": .string(name), "id": .string(ruleID)],
                "enabled": .bool(enabled),
                "verified": .bool(verified == true),
            ]
        }
    }

    // MARK: - Database Access

    private var canAccessDatabase: Bool {
        // Status checks must not join Mail's SQLite locking protocol.
        // Schema and journal checks belong to explicit read requests.
        do {
            let root = try resolveBookmarkURL() ?? mailDirectoryURL
            return try withSecurityScopedAccess(root) { root in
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
            let root = try resolveBookmarkURL() ?? mailDirectoryURL

            // Each store call finishes its database and file work before it returns,
            // so the grant must stay open until the operation returns.
            return try await withSecurityScopedAccess(root) { root in
                try await operation(store(for: root))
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
            let root = try resolveBookmarkURL() ?? mailDirectoryURL
            return try withSecurityScopedAccess(root) { root in
                try operation(mailDataURL(for: root))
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
    private func resolveBookmarkURL() throws -> URL? {
        guard let bookmarkData = UserDefaults.standard.data(forKey: mailDirectoryBookmarkKey) else {
            return nil
        }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                log.debug("Renewing the stale Mail folder bookmark")
                try withSecurityScopedAccess(url, storeBookmark)
            }
            return url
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

    private func storeBookmark(for url: URL) throws {
        let bookmarkData = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmarkData, forKey: mailDirectoryBookmarkKey)
        log.debug("Successfully created and stored bookmark")
    }

    // MARK: - UI

    /// Returns the selected Mail folder, or nil when the user dismisses the panel.
    @MainActor
    private func showFolderPicker() -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message =
            "Select ~/Library/Mail to read local mail. If access is canceled or denied, composition stays available."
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

/// A named list `mail_messages_search` can return.
enum MailView: String, Sendable {
    case recent
    case unread
    case inbox
    case drafts

    /// The mailbox role this view keeps, for the role views.
    var role: MailMailboxRole? {
        switch self {
        case .inbox: return .inbox
        case .drafts: return .drafts
        case .recent, .unread: return nil
        }
    }
}

/// Pure checks behind the search views, over plain rows so tests need no store.
enum MailViews {
    /// How many messages a role-view search scans at most to fill one page.
    static let maximumRoleViewScan = 2000

    /// The two facts about a listed message the views read.
    struct Row: Sendable, Equatable {
        let mailboxRowID: Int64
        let isRead: Bool
    }

    /// Whether a row is in a named view.
    static func matches(_ row: Row, view: MailView, rolesByRowID: [Int64: MailMailboxRole]) -> Bool {
        switch view {
        case .recent:
            return true
        case .unread:
            return !row.isRead
        case .inbox, .drafts:
            guard let role = view.role else { return false }
            return matches(row, role: role, rolesByRowID: rolesByRowID)
        }
    }

    /// Whether a row's home mailbox guesses to the role a role view keeps.
    static func matches(_ row: Row, role: MailMailboxRole, rolesByRowID: [Int64: MailMailboxRole]) -> Bool {
        rolesByRowID[row.mailboxRowID] == role
    }

    /// The guessed role of each mailbox row that has one, by row identifier.
    static func rolesByMailboxRowID(
        _ mailboxes: [(rowID: Int64, role: MailMailboxRole?)]
    ) -> [Int64: MailMailboxRole] {
        Dictionary(uniqueKeysWithValues: mailboxes.compactMap { rowID, role in role.map { (rowID, $0) } })
    }
}

/// Web addresses in a decoded body.
/// Ported from MailCTL's `extract_urls` and `_URL_RE` (mailctl/engine/emlx.py,
/// Federico Viticci, MIT licensed): `https?://` runs to whitespace or a quote
/// or angle bracket, trailing `).,;]>\"'` characters are trimmed, first
/// occurrence wins. The engine also reads HTML link targets and Mail's rich
/// links; the native body is the decoded text, or the HTML source when that
/// is all Mail kept, so this reads what is in that text.
enum MailLinks {
    static func urls(in text: String, limit: Int = 100) -> [String] {
        guard limit > 0,
            let regex = try? NSRegularExpression(pattern: "https?://[^\\s<>\"']+", options: [.caseInsensitive])
        else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var urls: [String] = []
        for match in regex.matches(in: text, range: whole) {
            guard let range = Range(match.range, in: text) else { continue }
            var url = String(text[range])
            while let last = url.last, ").,;]>\"'".contains(last) {
                url.removeLast()
            }
            guard !url.isEmpty, seen.insert(url).inserted else { continue }
            urls.append(url)
            if urls.count >= limit { break }
        }
        return urls
    }
}

/// Cuts body text the way the engine's `max_chars` does.
enum MailTextTruncation {
    static func truncated(_ text: String, maxChars: Int?) -> (text: String, truncated: Bool) {
        guard let maxChars, maxChars >= 0, text.count > maxChars else { return (text, false) }
        return (String(text.prefix(maxChars)), true)
    }
}

/// Accounts derived from the mailboxes the index lists.
enum MailAccountList {
    /// One mailbox as the grouping reads it.
    struct Row: Sendable {
        let accountID: String?
        let email: String?
        let mailboxID: String
    }

    /// One account the index names.
    struct Account: Sendable {
        let id: String
        var email: String?
        var mailboxIDs: [String]

        var value: Value {
            [
                "@id": .string(id),
                "email": email.map(Value.string) ?? .null,
                "mailboxCount": .int(mailboxIDs.count),
                "mailboxes": .array(mailboxIDs.map(Value.string)),
            ]
        }
    }

    /// Groups mailbox rows by account, skipping mailboxes with no account,
    /// ordered by account identifier.
    static func list(from rows: [Row]) -> [Account] {
        var byID: [String: Account] = [:]
        for row in rows {
            guard let accountID = row.accountID else { continue }
            var account = byID[accountID] ?? Account(id: accountID, email: nil, mailboxIDs: [])
            if account.email == nil { account.email = row.email }
            account.mailboxIDs.append(row.mailboxID)
            byID[accountID] = account
        }
        return byID.values.sorted { $0.id < $1.id }
    }
}

/// Counts the Envelope index can answer, shaped for `mail_store_stats`.
enum MailStoreStats {
    /// One mailbox and its indexed message count.
    struct MailboxRow: Sendable {
        let id: String
        let name: String?
        let role: MailMailboxRole?
        let indexedMessageCount: Int?
    }

    static func value(
        indexedMessageCount: Int?,
        mailboxes: [MailboxRow],
        accountCount: Int
    ) -> Value {
        [
            "indexedMessageCount": indexedMessageCount.map { Value.int($0) } ?? .null,
            "mailboxCount": .int(mailboxes.count),
            "accountCount": .int(accountCount),
            "mailboxes": .array(
                mailboxes.map { mailbox in
                    [
                        "@id": .string(mailbox.id),
                        "name": mailbox.name.map(Value.string) ?? .null,
                        "role": mailbox.role.map { Value.string($0.rawValue) } ?? .null,
                        "indexedMessageCount": mailbox.indexedMessageCount.map { Value.int($0) } ?? .null,
                    ]
                }
            ),
            "unavailable": [
                "unread": .string("The Envelope index does not expose a count by read state."),
                "flagged": .string("The Envelope index does not expose the flagged flag."),
                "urgent": .string("The Envelope index does not expose the urgent flag."),
                "followUp": .string("The Envelope index does not expose follow-up dates."),
                "categories": .string("The Envelope index does not expose inbox categories."),
                "generatedSummaries": .string("The Envelope index does not expose generated summaries."),
            ],
        ]
    }
}

/// How native Mail stands, shaped as the engine's doctor and capabilities
/// reports shaped theirs, the way `notes_status` shapes the Notes one.
/// Pure: the caller measures readability and counts, this only shapes.
enum MailStatus {
    static func report(
        readable: Bool,
        indexPresent: Bool,
        storeName: String?,
        mailboxCount: Int?
    ) -> Value {
        func feature(_ available: Bool, _ reason: String? = nil) -> Value {
            var entry: [String: Value] = ["available": .bool(available)]
            if let reason { entry["reason"] = .string(reason) }
            return .object(entry)
        }
        let readReason =
            readable ? nil : "The Mail index is not readable. Switch Mail off and on to select ~/Library/Mail."
        let envelopeReason = "The Envelope index does not expose this yet."
        return [
            "ok": .bool(readable),
            "store": [
                "readable": .bool(readable),
                "indexPresent": .bool(indexPresent),
                "version": storeName.map(Value.string) ?? .null,
            ],
            "helpers": [
                "envelope": ["ready": .bool(readable)]
            ],
            "mailboxes": mailboxCount.map { Value.int($0) } ?? .null,
            "accessLevel": .string("read"),
            "writes": feature(
                true,
                "Native Mail writes drive Apple Mail by scripting: they need Mail's \"Allow tools that make changes\" setting on, plus the macOS Automation permission for Mail, which Mail asks for the first time. Message writes also need the readable index to resolve each message."
            ),
            "capabilityHost": [
                "available": .bool(false),
                "reason": .string(
                    "Native Mail reads need no capability host. Mail writes still need Mail through Apple events."
                ),
            ],
            "features": [
                "mailboxes": feature(readable, readReason),
                "messageSearch": feature(readable, readReason),
                "messageRead": feature(readable, readReason),
                "messageHeaders": feature(readable, readReason),
                "messageBody": feature(readable, readReason),
                "messageLinks": feature(readable, readReason),
                "messageAttachments": feature(readable, readReason),
                "accounts": feature(readable, readReason),
                "storeStats": feature(readable, readReason),
                "compose": feature(true),
                "rules": feature(readable, readReason),
                "signatures": feature(readable, readReason),
                "smartMailboxes": feature(readable, readReason),
                "unsubscribeInfo": feature(
                    readable,
                    readable
                        ? "List-Unsubscribe targets and recorded decisions are read; the index unsubscribe_type bitmask is not exposed by Envelope."
                        : readReason
                ),
                "categories": feature(false, envelopeReason),
                "subcategory": feature(false, envelopeReason),
                "highImpact": feature(false, envelopeReason),
                "temporary": feature(false, envelopeReason),
                "generatedSummaries": feature(false, envelopeReason),
                "timeSensitive": feature(false, envelopeReason),
                "followUp": feature(false, envelopeReason),
                "remindMe": feature(
                    readable,
                    readable
                        ? "Remind Me entries come from remindMe.plist, joined by scanning for message_id hashes. The read_later_date union is not exposed by the Envelope index."
                        : readReason
                ),
                "sendLater": feature(false, envelopeReason),
                "events": feature(false, "Events in the index are not decoded by the native tools yet."),
                "dataDetection": feature(false, "Data detection is not decoded by the native tools yet."),
                "bodyIndex": feature(false, "There is no native body search index; body search is not available."),
                "biome": feature(false, "Biome data is not decoded."),
            ],
            "checks": [
                check(
                    name: "Mail index",
                    ok: readable,
                    detail:
                        readable
                        ? "The Envelope index is readable."
                        : "The Envelope index cannot be read with the current folder grant.",
                    fix: readable ? nil : "Switch Mail off and on to select ~/Library/Mail."
                ),
                check(
                    name: "Mailbox roles",
                    ok: readable,
                    detail:
                        readable
                        ? "Special mailboxes are guessed from their names."
                        : "Mailbox roles cannot be guessed until the index reads.",
                    fix: readable ? nil : "Switch Mail off and on to select ~/Library/Mail."
                ),
            ],
        ]
    }

    private static func check(name: String, ok: Bool, detail: String, fix: String?) -> Value {
        var entry: [String: Value] = [
            "name": .string(name),
            "status": .string(ok ? "ok" : "failed"),
            "detail": .string(detail),
        ]
        if let fix { entry["fix"] = .string(fix) }
        return .object(entry)
    }
}

/// Row width for `mail_messages_search`, as the engine spells it.
enum MailSearchFields: String, Sendable {
    case minimal
    case standard
    case full
}

/// The engine's common list arguments after mapping onto Envelope.
struct MailListOptions: Sendable {
    let account: String?
    let mailbox: String?
    let allMailboxes: Bool
    let unreadOnly: Bool
    let threads: Bool
    let since: Date?
    let limit: Int
    let offset: Int
    let fields: MailSearchFields
}

/// Resolves account and mailbox tokens over the mailbox list, as the
/// engine's `match_account` and `match_mailboxes` do (engine/accounts.py),
/// adapted to what Envelope records: an account is known by its identifier
/// and email only (no name), and a mailbox by its `store:row` @id, digits,
/// guessed role, name, and url. Ported from MailCTL by Federico Viticci
/// (MIT licensed).
enum MailSearchScope {
    /// One mailbox as resolution reads it.
    struct Row: Sendable {
        let idDescription: String
        let rowID: Int64
        let name: String?
        let url: String?
        let role: MailMailboxRole?
        let accountID: String?
        let accountEmail: String?
    }

    /// The mailboxes a token pair selects.
    struct Resolution: Sendable {
        let accountID: String?
        /// Nil when neither token selects a scope.
        let mailboxRowIDs: Set<Int64>?
        /// Set when the scope is exactly one mailbox, for the Envelope filter.
        let singleMailboxID: Envelope.Mailbox.ID?
    }

    /// Resolves the tokens, refusing unknown or ambiguous ones.
    ///
    /// An account token matches exactly by identifier or email first, then
    /// by unique substring; an ambiguous substring refuses rather than
    /// picking an account. A mailbox token matches by @id, then bare row
    /// digits, exact url, exact role, exact name, then substring of name
    /// or url, scoped to the account when one resolved. Several mailboxes
    /// may match; refusing to guess applies only to accounts.
    static func resolve(account: String?, mailbox: String?, mailboxes: [Row]) throws -> Resolution {
        var scoped = mailboxes
        var accountID: String?
        if let token = account?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            accountID = try matchAccount(token, in: mailboxes)
            scoped = mailboxes.filter { $0.accountID?.lowercased() == accountID?.lowercased() }
        }
        var matched: [Row]?
        if let token = mailbox?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            matched = try matchMailboxes(token, in: scoped)
        }
        let rowIDs: Set<Int64>?
        if let matched {
            rowIDs = Set(matched.map(\.rowID))
        } else if accountID != nil {
            rowIDs = Set(scoped.map(\.rowID))
        } else {
            rowIDs = nil
        }
        let single: Envelope.Mailbox.ID?
        if let matched, matched.count == 1 {
            single = Envelope.Mailbox.ID(matched[0].idDescription)
        } else if accountID != nil, scoped.count == 1 {
            single = Envelope.Mailbox.ID(scoped[0].idDescription)
        } else {
            single = nil
        }
        return Resolution(accountID: accountID, mailboxRowIDs: rowIDs, singleMailboxID: single)
    }

    private static func matchAccount(_ token: String, in mailboxes: [Row]) throws -> String {
        var emailByID: [String: String] = [:]
        var ids: [String] = []
        var seenIDs: Set<String> = []
        for row in mailboxes {
            guard let id = row.accountID else { continue }
            if seenIDs.insert(id).inserted {
                ids.append(id)
            }
            if emailByID[id] == nil {
                emailByID[id] = row.accountEmail
            }
        }
        let needle = token.lowercased()
        let exact = ids.filter { $0.lowercased() == needle || emailByID[$0]?.lowercased() == needle }
        let pool =
            exact.isEmpty
            ? ids.filter {
                $0.lowercased().contains(needle) || (emailByID[$0]?.lowercased().contains(needle) ?? false)
            }
            : exact
        guard let only = pool.first else {
            throw MailError.invalidArgument(
                "unknown account: \(token). Use an account @id or email from mail_accounts_list; account names are not in the Envelope index."
            )
        }
        guard pool.count == 1 else {
            throw MailError.invalidArgument(
                "account \(token) is ambiguous: it matches \(pool.sorted().joined(separator: ", ")). Use the full @id or email."
            )
        }
        return only
    }

    private static func matchMailboxes(_ token: String, in rows: [Row]) throws -> [Row] {
        let lower = token.lowercased()
        let tiers: [[Row]] = [
            rows.filter { $0.idDescription == token },
            rows.filter { token.allSatisfy(\.isNumber) && Int64(token) == $0.rowID },
            rows.filter { $0.url?.lowercased() == lower },
            rows.filter { $0.role?.rawValue == lower },
            rows.filter { $0.name?.lowercased() == lower },
            rows.filter {
                $0.name?.lowercased().contains(lower) ?? false
                    || $0.url?.lowercased().contains(lower) ?? false
            },
        ]
        for tier in tiers where !tier.isEmpty {
            return tier
        }
        throw MailError.invalidArgument(
            "unknown mailbox: \(token) (the mailbox does not exist in the local index). Use an @id from mail_mailboxes_list, a role, a name, or a url."
        )
    }
}

/// Mail property-list decoding and the plist-backed decoders.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed):
/// `unwrap_ubiquitous`, `decode_rules`, `decode_signatures`, and
/// `decode_smart_mailboxes` (engine/plists.py), plus the keyed-archiver
/// walk they share (engine/intelligence.py `walk_keyed_archiver`).
/// Criteria, actions, and local properties pass through as stored; nothing
/// here evaluates a rule or a smart mailbox.
enum MailPlists {
    static let syncedRulesName = "SyncedRules.plist"
    static let unsyncedRulesName = "UnsyncedRules.plist"
    static let rulesActiveStateName = "RulesActiveState.plist"
    static let syncedSmartMailboxesName = "SyncedSmartMailboxes.plist"
    static let smartMailboxesLocalName = "SmartMailboxesLocalProperties.plist"
    static let allSignaturesName = "AllSignatures.plist"
    static let remindMeName = "EMUbiquitouslyPersistedDictionary-com.apple.mail.remindMe.plist"
    static let listUnsubscribeInfoName =
        "EMUbiquitouslyPersistedDictionary-com.apple.mail.listUnsubscribeInfo.plist"

    /// A plist value as a tool `Value`. Data becomes its base64 text.
    static func value(from plist: Any?) -> Value {
        guard let plist, !(plist is NSNull) else { return .null }
        if let dict = plist as? [String: Any] {
            return .object(dict.mapValues { value(from: $0) })
        }
        if let array = plist as? [Any] {
            return .array(array.map { value(from: $0) })
        }
        if let string = plist as? String {
            return .string(string)
        }
        if let number = plist as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let kind = String(cString: number.objCType)
            if kind == "d" || kind == "f" {
                return .double(number.doubleValue)
            }
            if kind == "Q", number.uint64Value > UInt64(Int.max) {
                return .string("\(number.uint64Value)")
            }
            return .int(number.intValue)
        }
        if let date = plist as? Date {
            return .string(date.formatted(.iso8601))
        }
        if let data = plist as? Data {
            return .string(data.base64EncodedString())
        }
        return .null
    }

    /// Epoch seconds to ISO 8601 UTC, as the engine's `epoch_to_iso`:
    /// numbers and dates convert (0 is null), strings pass through trimmed.
    static func epochISO(_ value: Any?) -> String? {
        epochDate(value)?.formatted(.iso8601)
    }

    /// Epoch seconds as a date, for sorting and filtering.
    static func epochDate(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        if let date = value as? Date {
            return date
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return ISO8601DateFormatter().date(from: trimmed)
                ?? ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: trimmed)?.date
        }
        if let number = value as? NSNumber {
            let seconds = number.doubleValue
            guard seconds.isFinite, seconds != 0 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    /// Maps logical keys to values for ubiquitous dictionaries:
    /// `data.<key>.value` unwraps to the payload; bare dictionaries pass through.
    static func unwrapUbiquitous(_ plist: Any?) -> [String: Any] {
        guard let dict = plist as? [String: Any] else { return [:] }
        let data: [String: Any]
        if let raw = dict["data"] {
            guard let unwrapped = raw as? [String: Any] else { return [:] }
            data = unwrapped
        } else {
            data = dict
        }
        var out: [String: Any] = [:]
        for (key, entry) in data {
            if let entryDict = entry as? [String: Any], let payload = entryDict["value"] {
                out[key] = payload
            } else {
                out[key] = entry
            }
        }
        return out
    }

    /// The rule and smart-mailbox definitions in one plist blob: a list, a
    /// keyed archiver, or a ubiquitous or plain dictionary of definitions.
    private static func nodes(of blob: Any?) -> [Any] {
        guard let blob, !(blob is NSNull) else { return [] }
        if let list = blob as? [Any] {
            return list
        }
        guard let dict = blob as? [String: Any] else { return [] }
        if dict["$objects"] != nil || dict["$top"] != nil {
            guard let resolved = walkKeyedArchiver(dict) else { return [] }
            if let list = resolved as? [Any] {
                return list
            }
            if let resolvedDict = resolved as? [String: Any] {
                return Array(resolvedDict.values)
            }
            return [resolved]
        }
        let payload = unwrapUbiquitous(dict)
        return payload.isEmpty ? Array(dict.values) : Array(payload.values)
    }

    /// Resolves an NSKeyedArchiver plist through its `$top`.
    ///
    /// Foundation parses archiver UIDs as CFKeyedArchiverUID, which has no
    /// public Swift accessor; its description carries `{value = N}`. An
    /// unparseable or out-of-range reference resolves to nil, as the
    /// engine's walk does.
    static func walkKeyedArchiver(_ plist: [String: Any]) -> Any? {
        let objects = (plist["$objects"] as? [Any]) ?? []
        let top = (plist["$top"] as? [String: Any]) ?? [:]
        // The engine's `unarchive_keyed` unwraps a lone root reference
        // instead of returning the $top wrapper dictionary.
        if let root = top["root"] {
            return resolveUID(root, objects: objects, seen: [])
        }
        return resolveUID(top, objects: objects, seen: [])
    }

    private static func resolveUID(_ object: Any, objects: [Any], seen: Set<Int>) -> Any? {
        if let index = keyedArchiverUIDIndex(object) {
            guard !seen.contains(index), objects.indices.contains(index) else { return nil }
            return resolveUID(objects[index], objects: objects, seen: seen.union([index]))
        }
        if let dict = object as? [String: Any] {
            if let string = dict["NS.string"] {
                return resolveUID(string, objects: objects, seen: seen)
            }
            if dict["NSString"] != nil, dict["NSAttributes"] != nil || dict["$class"] != nil,
                let text = dict["NSString"]
            {
                return resolveUID(text, objects: objects, seen: seen)
            }
            if let keys = dict["NS.keys"] as? [Any], let values = dict["NS.objects"] as? [Any] {
                var out: [String: Any] = [:]
                for (key, value) in zip(keys, values) {
                    guard let resolvedKey = resolveUID(key, objects: objects, seen: seen),
                        let resolvedValue = resolveUID(value, objects: objects, seen: seen)
                    else { continue }
                    out[keyString(resolvedKey)] = resolvedValue
                }
                return out
            }
            if dict["NS.keys"] == nil, let values = dict["NS.objects"] as? [Any] {
                // An archived array: the engine's other walk
                // (`unarchive_keyed`) resolves this shape to the list.
                return values.compactMap { resolveUID($0, objects: objects, seen: seen) }
            }
            var out: [String: Any] = [:]
            for (key, value) in dict where !["$class", "$classes", "$classname"].contains(key) {
                if let resolved = resolveUID(value, objects: objects, seen: seen) {
                    out[key] = resolved
                }
            }
            return out
        }
        if let array = object as? [Any] {
            return array.compactMap { resolveUID($0, objects: objects, seen: seen) }
        }
        if let string = object as? String, string == "$null" {
            return nil
        }
        return object
    }

    private static func keyedArchiverUIDIndex(_ object: Any) -> Int? {
        let description = "\(object)"
        // A container's description also contains its members' markers, so
        // only a value that is itself a UID (its description starts with
        // the marker) counts.
        guard description.hasPrefix("<CFKeyedArchiverUID"), let marker = description.range(of: "value = ") else {
            return nil
        }
        let digits = description[marker.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    /// The first present value among keys, skipping nulls.
    private static func firstValue(_ keys: [String], in dict: [String: Any]) -> Any? {
        for key in keys {
            if let value = dict[key], !(value is NSNull) {
                return value
            }
        }
        return nil
    }

    /// A dictionary key as text, for matching across number and string forms.
    static func keyString(_ value: Any) -> String {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() || String(cString: number.objCType) == "d"
                || String(cString: number.objCType) == "f"
            {
                return "\(number.doubleValue)"
            }
            return "\(number.int64Value)"
        }
        return "\(value)"
    }

    private static func truthy(_ value: Any) -> Bool {
        if let number = value as? NSNumber {
            return number.boolValue || number.doubleValue != 0
        }
        if let string = value as? String {
            return !string.isEmpty
        }
        if let dict = value as? [String: Any], let payload = dict["value"] {
            return truthy(payload)
        }
        return true
    }

    /// Whether each rule is on comes from the active-state list when it
    /// names the rule, else the rule's own Enabled value.
    static func rules(synced: Any?, unsynced: Any?, active: Any?) -> [Value] {
        var activeMap: [String: Any] = [:]
        if let dict = active as? [String: Any] {
            activeMap = dict["data"] != nil ? unwrapUbiquitous(dict) : dict
        }
        func entry(_ node: Any, synced isSynced: Bool) -> Value? {
            guard let dict = node as? [String: Any] else { return nil }
            let name = firstValue(["RuleName", "name", "Name"], in: dict)
            let identifier = firstValue(["RuleId", "UniqueId", "id", "uuid"], in: dict) ?? name
            let activeValue: Value
            if let identifier, let stored = activeMap[keyString(identifier)] {
                activeValue = .bool(truthy(stored))
            } else if let enabled = dict["Enabled"], !(enabled is NSNull) {
                activeValue = .bool(truthy(enabled))
            } else {
                activeValue = .null
            }
            return .object([
                "id": value(from: identifier),
                "name": value(from: name),
                "synced": .bool(isSynced),
                "active": activeValue,
                "criteria": value(from: firstValue(["Criteria", "criteria"], in: dict)),
                "actions": value(from: firstValue(["Actions", "actions"], in: dict)),
            ])
        }
        return nodes(of: synced).compactMap { entry($0, synced: true) }
            + nodes(of: unsynced).compactMap { entry($0, synced: false) }
    }

    /// Smart mailbox definitions with their local properties attached by
    /// id. Definitions only; nothing evaluates the criteria.
    static func smartMailboxes(synced: Any?, local: Any?) -> [Value] {
        var localMap: [String: Any] = [:]
        if let dict = local as? [String: Any] {
            localMap = dict["data"] != nil ? unwrapUbiquitous(dict) : dict
        }
        return nodes(of: synced).compactMap { node -> Value? in
            guard let dict = node as? [String: Any] else { return nil }
            let identifier = firstValue(["MailboxID", "uuid", "UniqueId", "id"], in: dict)
            var object: [String: Value] = [
                "id": value(from: identifier),
                "name": value(
                    from: firstValue(["MailboxName", "name", "Name", "smartMailboxName"], in: dict)
                ),
                "allCriteriaMustBeSatisfied": value(
                    from: firstValue(
                        ["MailboxAllCriteriaMustBeSatisfied", "AllCriteriaMustBeSatisfied"],
                        in: dict
                    )
                ),
                "criteria": value(
                    from: firstValue(["MailboxCriteria", "Criteria", "criteria", "AllCriteria"], in: dict)
                ),
                "evaluated": .bool(false),
            ]
            if let identifier, let localValue = localMap[keyString(identifier)] {
                object["local"] = value(from: localValue)
            }
            return .object(object)
        }
    }

    /// One `.mailsignature` file: header lines, then the signature text.
    static func parseMailSignature(_ text: String) -> (headers: [String: String], body: String, name: String?) {
        var headers: [String: String] = [:]
        var body = text
        if let split = text.range(of: "\n\n") {
            let head = text[..<split.lowerBound]
            body = String(text[split.upperBound...])
            for line in head.split(separator: "\n", omittingEmptySubsequences: false) {
                if let colon = line.firstIndex(of: ":") {
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                    headers[name] = String(line[line.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return (headers, body, headers["Name"] ?? headers["name"])
    }

    /// Signatures from AllSignatures and the `.mailsignature` files,
    /// merged by id (the file stem), as the engine merges them.
    static func signatures(
        allSignatures: Any?,
        files: [(String, String)],
        includeBody: Bool
    ) -> [Value] {
        var items: [[String: Value]] = []
        var seen: Set<String> = []
        var nodes: [Any] = []
        if let list = allSignatures as? [Any] {
            nodes = list
        } else if let dict = allSignatures as? [String: Any] {
            let payload = unwrapUbiquitous(dict)
            if let list = payload["Signatures"] as? [Any] {
                nodes = list
            } else if let list = payload["signatures"] as? [Any] {
                nodes = list
            } else {
                nodes = payload.map { key, value -> Any in
                    var entry: [String: Any] = ["id": key]
                    if let valueDict = value as? [String: Any] {
                        entry.merge(valueDict) { _, new in new }
                    } else {
                        entry["name"] = value
                    }
                    return entry
                }
            }
        }
        for node in nodes {
            guard let dict = node as? [String: Any] else { continue }
            let rawID = firstValue(["SignatureUniqueId", "UniqueId", "id", "uuid", "key"], in: dict)
            let identifier = rawID.map { keyString($0) } ?? ""
            var entry: [String: Value] = [
                "id": identifier.isEmpty ? .null : .string(identifier),
                "name": value(from: firstValue(["SignatureName", "name", "Name"], in: dict)),
                "accounts": value(from: firstValue(["Accounts", "accounts"], in: dict)),
            ]
            if includeBody, let body = dict["body"], !(body is NSNull) {
                entry["body"] = value(from: body)
            }
            items.append(entry)
            if !identifier.isEmpty {
                seen.insert(identifier)
            }
        }
        for (filename, text) in files {
            let parsed = parseMailSignature(text)
            let stem = (filename as NSString).deletingPathExtension
            if seen.contains(stem) {
                if let index = items.firstIndex(where: { $0["id"] == .string(stem) }) {
                    if includeBody {
                        items[index]["body"] = .string(parsed.body)
                    }
                    if items[index]["file"] == nil {
                        items[index]["file"] = .string(filename)
                    }
                }
            } else {
                var entry: [String: Value] = [
                    "id": .string(stem),
                    "name": .string(parsed.name ?? stem),
                    "file": .string(filename),
                ]
                if includeBody {
                    entry["body"] = .string(parsed.body)
                }
                items.append(entry)
            }
        }
        return items.map(Value.object)
    }
}

/// Remind Me entries decoded from remindMe.plist and joined to messages.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed):
/// `decode_remind_me_plist` (engine/plists.py), `normalize_message_hash`
/// and `join_remind_me` (engine/intelligence.py). The plist keys are
/// `messages.message_id` hashes; Envelope exposes that column only as the
/// text of each scanned message, so the join is over scanned rows and the
/// scan bound is reported by the caller.
enum MailRemindMe {
    /// One remindMe.plist entry.
    struct Entry: Sendable {
        let hashKey: String
        let hashValue: Value
        let date: String?
        let displayDate: String?
        let messageID: String?
        let reminderDate: Date?
    }

    /// One scanned index message, as the join reads it.
    struct MessageRow: Sendable {
        let id: String
        let mailboxRowID: Int64
        let subject: String?
        let sender: String?
        let date: Date
        let isRead: Bool
        let messageID: String?
        let mailboxURL: String?

        var value: Value {
            [
                "@id": .string(id),
                // The string form of the home mailbox's `Mailbox.ID`, `store:rowID`.
                "mailbox": .string(id.split(separator: ":").prefix(2).joined(separator: ":")),
                "subject": subject.map(Value.string) ?? .null,
                "sender": ["email": sender.map(Value.string) ?? .null],
                "dateReceived": .string(date.formatted(.iso8601)),
                "isRead": .bool(isRead),
            ]
        }

        func value(forFields fields: MailSearchFields) -> Value {
            var object = value.objectValue ?? [:]
            if fields == .minimal {
                object.removeValue(forKey: "mailbox")
            }
            if fields == .full {
                object["messageID"] = messageID.map(Value.string) ?? .null
                object["mailboxURL"] = mailboxURL.map(Value.string) ?? .null
            }
            return .object(object)
        }
    }

    /// The keys under which a hash or a message_id text can be found:
    /// the raw text, and its integer form when it parses as one.
    static func aliases(for text: String) -> Set<String> {
        var aliases: Set<String> = [text]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        aliases.insert(trimmed)
        if let number = Int64(trimmed) {
            aliases.insert("\(number)")
        }
        return aliases
    }

    /// The hash as the engine normalizes it: an integer when the key
    /// reads as one, else the trimmed text, else null.
    static func normalizedHash(_ key: String) -> Value {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .null
        }
        if let number = Int64(trimmed) {
            return .int(Int(number))
        }
        return .string(trimmed)
    }

    /// Decodes the ubiquitous remindMe dictionary, ordered by hash key.
    static func entries(fromPlist plist: Any?) -> [Entry] {
        let mapping = MailPlists.unwrapUbiquitous(plist)
        return mapping.keys.sorted().map { key in
            let dict = (mapping[key] as? [String: Any]) ?? [:]
            let messageIDValue =
                dict["message-id"] ?? dict["message_id"]
            return Entry(
                hashKey: key,
                hashValue: normalizedHash(key),
                date: MailPlists.epochISO(dict["date"]),
                displayDate: MailPlists.epochISO(dict["display-date"] ?? dict["display_date"]),
                messageID: messageIDValue.map { MailPlists.keyString($0) },
                reminderDate: MailPlists.epochDate(dict["date"])
            )
        }
    }

    /// Joins entries to scanned messages, then applies the engine's
    /// joined-only scope filters when a mailbox scope, unread, or since
    /// is present. Joined items come first by message date, newest first;
    /// unjoined items follow by reminder date.
    static func join(
        entries: [Entry],
        messages: [MessageRow],
        fields: MailSearchFields,
        mailboxRowIDs: Set<Int64>?,
        unreadOnly: Bool,
        since: Date?
    ) -> (items: [Value], joinedCount: Int) {
        var index: [String: MessageRow] = [:]
        for message in messages {
            guard let messageID = message.messageID else { continue }
            for alias in aliases(for: messageID) where index[alias] == nil {
                index[alias] = message
            }
        }
        let scoped = mailboxRowIDs != nil || unreadOnly || since != nil
        var joined: [(Entry, MessageRow)] = []
        var unjoined: [Entry] = []
        for entry in entries {
            let message = aliases(for: entry.hashKey).compactMap { index[$0] }.first
            guard let message else {
                if !scoped {
                    unjoined.append(entry)
                }
                continue
            }
            if let mailboxRowIDs, !mailboxRowIDs.contains(message.mailboxRowID) {
                continue
            }
            if unreadOnly, message.isRead {
                continue
            }
            if let since, message.date < since {
                continue
            }
            joined.append((entry, message))
        }
        joined.sort { lhs, rhs in
            if lhs.1.date != rhs.1.date {
                return lhs.1.date > rhs.1.date
            }
            return (lhs.0.reminderDate ?? .distantPast) > (rhs.0.reminderDate ?? .distantPast)
        }
        unjoined.sort { lhs, rhs in
            if lhs.reminderDate != rhs.reminderDate {
                return (lhs.reminderDate ?? .distantPast) > (rhs.reminderDate ?? .distantPast)
            }
            return lhs.hashKey < rhs.hashKey
        }
        func item(_ entry: Entry, _ message: MessageRow?) -> Value {
            [
                "messageIdHash": entry.hashValue,
                "date": entry.date.map(Value.string) ?? .null,
                "displayDate": entry.displayDate.map(Value.string) ?? .null,
                "messageId": entry.messageID.map(Value.string) ?? .null,
                "id": message.map { Value.string($0.id) } ?? .null,
                "source": .string("remindMe"),
                "message": message.map { $0.value(forFields: fields) } ?? .null,
            ]
        }
        let items = joined.map { item($0.0, $0.1) } + unjoined.map { item($0, nil) }
        return (items, joined.count)
    }
}

/// The bounded newest-first scan behind the Remind Me join.
enum MailRemindMeScan {
    static let maximumScanned = 5000

    /// Scans pages until every wanted hash is matched, the index ends,
    /// or 5000 messages have been examined.
    static func scan(
        store: Envelope.Store,
        wantedHashes: Set<String>
    ) async throws -> (messages: [MailRemindMe.MessageRow], scannedCount: Int, exhaustive: Bool) {
        let wanted = Set(wantedHashes.flatMap { MailRemindMe.aliases(for: $0) })
        guard !wanted.isEmpty else { return ([], 0, true) }
        var messages: [MailRemindMe.MessageRow] = []
        var found: Set<String> = []
        var cursor: Envelope.Message.FetchRequest.Cursor?
        var scanned = 0
        var exhausted = false
        while scanned < maximumScanned {
            var request = Envelope.Message.FetchRequest(limit: maximumLimit)
            request.cursor = cursor
            let page = try await store.search(request)
            scanned += page.records.count
            for message in page.records {
                messages.append(
                    MailRemindMe.MessageRow(
                        id: message.id.description,
                        mailboxRowID: message.id.mailboxID,
                        subject: message.subject,
                        sender: message.sender,
                        date: message.date,
                        isRead: message.isRead,
                        messageID: message.messageID,
                        mailboxURL: message.mailboxURL
                    )
                )
                if let messageID = message.messageID {
                    found.formUnion(MailRemindMe.aliases(for: messageID))
                }
            }
            if page.records.isEmpty {
                exhausted = true
                break
            }
            if wanted.isSubset(of: found) {
                break
            }
            guard let next = page.nextCursor else {
                exhausted = true
                break
            }
            cursor = next
        }
        return (messages, scanned, exhausted)
    }
}

/// List-Unsubscribe targets, one-click detection, and recorded decisions.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed):
/// `parse_list_unsubscribe`, `parse_list_unsubscribe_post`, and
/// `decode_unsubscribe_decisions` (engine/unsubscribe.py). The index
/// `unsubscribe_type` bitmask has no Envelope counterpart, so `type` here
/// reports the absent code and the caller names the gap.
enum MailUnsubscribe {
    /// One accept/ignore decision from listUnsubscribeInfo.plist.
    struct Decision: Sendable {
        let key: String
        let kind: String?
        let identifier: String
        let decision: Value
    }

    /// The bitmask decode the engine reports, for a code when one is known.
    static func decodeType(code: Int?) -> Value {
        guard let code else {
            return [
                "code": .null,
                "mailto": .bool(false),
                "http": .bool(false),
                "oneClick": .bool(false),
                "flags": .array([]),
                "present": .bool(false),
                "usable": .bool(false),
            ]
        }
        let flags: [String] = [(1, "mailto"), (2, "http"), (4, "oneClick")]
            .filter { code & $0.0 != 0 }
            .map(\.1)
        return [
            "code": .int(code),
            "mailto": .bool(code & 1 != 0),
            "http": .bool(code & 2 != 0),
            "oneClick": .bool(code & 4 != 0),
            "flags": .array(flags.map(Value.string)),
            "present": .bool(true),
            "usable": .bool(code != 0),
        ]
    }

    /// List-Unsubscribe targets in order, duplicates removed. Angle-bracket
    /// targets win; bare mailto and http URIs are the fallback.
    static func targets(in header: String?) -> [(type: String, uri: String)] {
        guard let header, !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var uris = captures(pattern: "<([^>]+)>", in: header)
        if uris.isEmpty {
            uris = captures(pattern: "(?i)\\b((?:mailto|https?):[^\\s,>]+)", in: header)
        }
        var seen: Set<String> = []
        var targets: [(String, String)] = []
        for uri in uris {
            let trimmed = uri.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            targets.append((trimmed.lowercased().hasPrefix("mailto:") ? "mailto" : "http", trimmed))
        }
        return targets
    }

    /// Whether List-Unsubscribe-Post asks for one-click unsubscribe.
    static func isOneClick(header: String?) -> Bool {
        header?.lowercased().contains("list-unsubscribe=one-click") ?? false
    }

    private static func captures(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: whole).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
    }

    /// Decodes listUnsubscribeInfo.plist decisions, keyed `L:<list-id>` or
    /// `S:<sender>`, ordered by key.
    static func decodeDecisions(plist: Any?) -> [Decision] {
        let mapping = MailPlists.unwrapUbiquitous(plist)
        return mapping.keys.sorted().map { key in
            var decision = mapping[key] ?? NSNull()
            if let dict = decision as? [String: Any] {
                decision = dict["value"] ?? dict
            }
            if let dict = decision as? [String: Any] {
                decision = dict["decision"] ?? dict["value"] ?? NSNull()
            }
            let kind: String?
            let identifier: String
            if key.hasPrefix("L:") {
                kind = "list"
                identifier = String(key.dropFirst(2))
            } else if key.hasPrefix("S:") {
                kind = "sender"
                identifier = String(key.dropFirst(2))
            } else {
                kind = nil
                identifier = key
            }
            return Decision(
                key: key,
                kind: kind,
                identifier: identifier,
                decision: MailPlists.value(from: decision)
            )
        }
    }

    /// The recorded decision for a list, else a sender, else null. A list
    /// decision wins over a sender decision; the plist loses the file
    /// order the engine's lookup walks, so this order is the native one.
    static func lookup(_ decisions: [Decision], listID: String?, sender: String?) -> Value {
        func find(kind: String, prefix: String, identifier: String?) -> Value? {
            guard let identifier else { return nil }
            let wanted: Set<String> = ["\(prefix):\(identifier)", identifier.hasPrefix("\(prefix):") ? identifier : ""]
            for decision in decisions where decision.kind == kind {
                if wanted.contains(decision.key) || decision.identifier == identifier {
                    return decision.decision
                }
            }
            return nil
        }
        return find(kind: "list", prefix: "L", identifier: listID)
            ?? find(kind: "sender", prefix: "S", identifier: sender)
            ?? .null
    }

    /// The unsubscribe read side for one message's headers.
    static func infoValue(
        id: String,
        headers: [(name: String, value: String)],
        decisions: [Decision]
    ) -> Value {
        func header(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name.lowercased() }?.value
        }
        let sender = header("From")
        let listID = header("List-Id")
        return [
            "@id": .string(id),
            "type": decodeType(code: nil),
            "targets": .array(
                targets(in: header("List-Unsubscribe")).map { target in
                    ["type": .string(target.type), "uri": .string(target.uri)]
                }
            ),
            "oneClickHeader": .bool(isOneClick(header: header("List-Unsubscribe-Post"))),
            "listId": listID.map(Value.string) ?? .null,
            "sender": sender.map(Value.string) ?? .null,
            "decision": lookup(decisions, listID: listID, sender: sender),
            "unavailable": [
                "unsubscribeType": .string(
                    "The Envelope index does not expose the unsubscribe_type bitmask, so type reports no code; targets come from the message headers."
                )
            ],
        ]
    }
}

extension EngineCatalog {
    /// The engine whose tools iMCP offers under the Mail service.
    static let mailEngine = "mail"
}

enum MailError: LocalizedError, CustomStringConvertible, Equatable {
    case invalidArgument(String)
    case accessExpired
    case folderNotReadable
    case composeFailed

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let message):
            return "Invalid argument: \(message)"
        case .accessExpired:
            return "Mail folder access has expired. Switch Mail off and on to select the folder again."
        case .folderNotReadable:
            return
                "Mail folder access is unavailable. Switch Mail off and on to select ~/Library/Mail. Composition remains available."
        case .composeFailed:
            return "The default email app could not open the compose URL."
        }
    }
}

struct MailToolError: LocalizedError, CustomStringConvertible {
    let underlying: any Swift.Error

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch underlying {
        case Envelope.MailError.mailboxNotFound:
            return
                "Invalid argument: mailbox does not exist in the local index. Use a current @id string from mail_mailboxes_list, for example \"V10:12\"; do not use the url field."
        case Envelope.Message.FetchRequest.ValidationError.limitOutOfRange:
            return "Invalid argument: limit must be 1 through 100"
        case Envelope.Message.FetchRequest.ValidationError.invalidDateRange:
            return "Invalid argument: start must be before end"
        case Envelope.MailError.indexNotFound:
            return
                "Mail access is unavailable: no local Envelope Index was found. Switch Mail off and on to select ~/Library/Mail."
        case Envelope.MailError.indexNotReadable:
            return
                "Mail access is unavailable. The index and its live WAL files must be readable. Switch Mail off and on to retry folder access."
        case Envelope.MailError.unsupportedJournalMode:
            return
                "Mail reading is unavailable because the index is not in WAL mode. iMCP+ will not change Mail's database settings."
        case Envelope.MailError.databaseBusy:
            return "Mail reading is busy. Try again later; iMCP+ does not wait for database locks."
        case Envelope.MailError.unsupportedMailbox:
            return "Unsupported mailbox storage mapping. Metadata search and composition remain available."
        default:
            return underlying.localizedDescription
        }
    }
}

extension Envelope.Account {
    var value: Value {
        [
            "@id": .string(id),
            "email": email.map(Value.string) ?? .null,
        ]
    }
}

extension Envelope.Mailbox {
    /// The mailbox's guessed special role, if its name or URL names one.
    var role: MailMailboxRole? {
        MailMailboxRole.heuristic(name: name, url: url)
    }

    /// The mailbox as a JSON object for tool output.
    var value: Value {
        [
            "@id": .string(id.description),
            "name": name.map(Value.string) ?? .null,
            "url": url.map(Value.string) ?? .null,
            "role": role.map { Value.string($0.rawValue) } ?? .null,
            "account": account?.value ?? .null,
        ]
    }
}

extension Envelope.Message {
    /// The record as a JSON object for tool output.
    var value: Value {
        [
            "@id": .string(id.description),
            // The string form of the home mailbox's `Mailbox.ID`, `store:rowID`.
            "mailbox": .string("\(id.store):\(id.mailboxID)"),
            "subject": subject.map(Value.string) ?? .null,
            "sender": [
                "email": sender.map(Value.string) ?? .null
            ],
            "dateReceived": .string(date.formatted(.iso8601)),
            "isRead": .bool(isRead),
        ]
    }

    /// The record at one row width.
    ///
    /// Minimal drops the mailbox (the engine's minimal rows carry id, date,
    /// sender, subject and read state; its flagged, conversationId and
    /// threadRef have no Envelope counterpart and are omitted at every
    /// width). Full adds the index `message_id` text and the home mailbox
    /// URL when Envelope records them.
    func value(forFields fields: MailSearchFields) -> Value {
        switch fields {
        case .minimal:
            return [
                "@id": .string(id.description),
                "subject": subject.map(Value.string) ?? .null,
                "sender": [
                    "email": sender.map(Value.string) ?? .null
                ],
                "dateReceived": .string(date.formatted(.iso8601)),
                "isRead": .bool(isRead),
            ]
        case .standard:
            return value
        case .full:
            var object = value.objectValue ?? [:]
            object["messageID"] = messageID.map(Value.string) ?? .null
            object["mailboxURL"] = mailboxURL.map(Value.string) ?? .null
            return .object(object)
        }
    }
}

extension Envelope.Content {
    /// The content as a JSON object for tool output.
    /// - Parameter maxChars: When given, the text is cut after it and `truncated` says whether it was.
    func value(for identifier: Envelope.Message.Identifier, maxChars: Int? = nil) -> Value {
        let cut = MailTextTruncation.truncated(body, maxChars: maxChars)
        var object: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "EmailMessage",
            "@id": .string(identifier.description),
            "headers": .array(headers.map { ["name": .string($0.name), "value": .string($0.value)] }),
            "text": .string(cut.text),
            "encodingFormat": .string(mediaType),
            "attachment": .array(attachments.map(\.value)),
        ]
        if maxChars != nil {
            object["truncated"] = .bool(cut.truncated)
        }
        return .object(object)
    }
}

extension Envelope.Content.Attachment {
    /// The attachment as a JSON object for tool output.
    var value: Value {
        [
            "name": filename.map(Value.string) ?? .null,
            "encodingFormat": .string(mediaType),
            "isStoredSeparately": .bool(isStoredSeparately),
        ]
    }
}

extension Envelope.Store.SearchResult {
    var value: Value {
        Self.pageValue(records: records, nextCursor: nextCursor, indexedMessageCount: indexedMessageCount)
    }

    /// Returns the value of one page of search results.
    ///
    /// When `indexedMessageCount` is `nil`,
    /// the scope count is unavailable because it passed the time limit.
    static func pageValue(
        records: [Envelope.Message],
        nextCursor: Envelope.Message.FetchRequest.Cursor?,
        indexedMessageCount: Int?,
        fields: MailSearchFields = .standard
    ) -> Value {
        let description: String
        switch indexedMessageCount {
        case 0:
            description =
                "No messages are indexed locally in the selected scope. The mailbox may be empty or Mail may not have indexed it yet. Open Mail to check account sync."
        case nil:
            description =
                "The number of indexed messages in the selected scope could not be counted within the time limit, so the count is unavailable. Sync status and server message counts are unavailable."
        default:
            description =
                "The count covers locally indexed messages in the selected scope before search filters and pagination. Sync status and server message counts are unavailable."
        }
        return [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(records.map { $0.value(forFields: fields) }),
            "nextCursor": nextCursor.map { .string($0.description) } ?? .null,
            "localIndex": [
                "indexedMessageCount": indexedMessageCount.map { Value.int($0) } ?? .null,
                "syncStatus": "unknown",
                "description": .string(description),
            ],
        ]
    }
}

/// A draft that the default email app opens from a `mailto` URL.
struct MailComposition {
    /// Comma-separated recipient addresses.
    var to: String?
    var cc: String?
    var bcc: String?
    var subject: String?
    /// Plain-text body. Line breaks of any kind become CRLF in the URL.
    var body: String?

    var url: URL {
        get throws {
            let forbidden = CharacterSet.controlCharacters.union(.newlines)
            for field in [to, cc, bcc, subject].compactMap({ $0 }) {
                guard !field.unicodeScalars.contains(where: forbidden.contains) else {
                    throw MailError.invalidArgument(
                        "recipients and subject must not contain line breaks or control characters"
                    )
                }
            }

            let body = body?
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
            let fields = [("cc", cc), ("bcc", bcc), ("subject", subject), ("body", body)]
                .compactMap { name, value in value.map { name + "=" + Self.encode($0) } }
            let recipients = (to ?? "")
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { Self.encode(String($0)) }
                .joined(separator: ",")

            let query = fields.isEmpty ? "" : "?" + fields.joined(separator: "&")
            guard let url = URL(string: "mailto:" + recipients + query) else {
                throw MailError.composeFailed
            }
            return url
        }
    }

    /// Opens the draft. The opener returns whether an app accepted the URL.
    func open(using opener: (URL) -> Bool) throws {
        guard opener(try url) else {
            throw MailError.composeFailed
        }
    }

    /// Encodes everything but RFC 3986 unreserved characters,
    /// so no part of a field can act as a `mailto` delimiter.
    private static func encode(_ text: String) -> String {
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
        )
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}

// MARK: - Tier D writes (engines#10)

/// Changing mail through Apple Mail, by scripting.
///
/// Identity (the crux): Mail numbers a message with the same ROWID the Envelope
/// Index keeps it under (the engine's writes.py makes the same claim and its
/// capability host asks Mail for that exact row, then checks the Message-ID
/// header). So an Envelope record's row number is the Mail.app message `id`,
/// scoped to the record's home mailbox: the @id's mailbox component is the home
/// mailbox row, resolved to a Mail account and mailbox path from the index's
/// mailbox list. Envelope exposes no homeMailboxIDs or label membership
/// (imcp_plus#38, not yet released upstream), so a message filed under several
/// labels is addressed through its home mailbox only, and the Message-ID header
/// (when the index column holds an RFC 5322 id) is checked against Mail's own
/// source before anything changes. When the row number does not land — Mail's
/// numbering differing, or the row being stale — resolution falls back to
/// messages in that mailbox whose date, sender, and subject exactly match the
/// index record, refusing when more than one does, and to a Message-ID header
/// match among those when the index records one. A write is never aimed by
/// subject matching alone where ambiguity is possible.
///
/// Every write checks first, changes second: expectations are compared with the
/// fresh index records (and Mail's candidates) before any changing script runs,
/// the changing script re-verifies subject, sender, date, and Message-ID inside
/// Mail immediately before it mutates, and the result is read back (Mail's own
/// fields after the change, plus an Envelope re-read where the index can answer).
/// A script that fails after Mail may have acted reports `outcome_unknown`
/// (`changed: null`), never a plain failure, mirroring the engine's writes.py.
///
/// Parts of this layer are ported from MailCTL by Federico Viticci (MIT
/// licensed): the mailbox-path and Gmail-label reasoning, the Superhuman label
/// refusal, the expectation and tally shapes (engine/writes.py), the draft
/// text composition, delivered-to addresses, attachment limits and staging,
/// the request-id dedupe, and the templates (engine/drafts.py,
/// engine/templates.py, engine/mcp/attachments.py). Each port says so again
/// where it lands.
enum MailWritePaths {
    static var supportDirectory: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP")
    }

    /// Where inline attachment bytes are staged for Mail to attach.
    static var stagingDirectory: URL {
        supportDirectory.appendingPathComponent("MailDraftStaging")
    }

    /// Where draft request-id records are kept.
    static var draftRequestsDirectory: URL {
        supportDirectory.appendingPathComponent("MailDraftRequests")
    }

    /// Where iMCP's own draft templates are kept.
    static var templatesDirectory: URL {
        supportDirectory.appendingPathComponent("MailTemplates")
    }
}

/// A Tier D write refusal or failure. The code word leads the description, as
/// the engine's error codes do, so callers can match on it.
enum MailWriteError: LocalizedError, CustomStringConvertible, Equatable {
    case messageNotFound(String)
    case referenceAmbiguous(String)
    case expectationFailed(String)
    case globalIDUnsupported
    case accountMismatch(String)
    case accountHasNoAddress(String)
    case gmailLabelStore(String)
    case superhumanMailbox(String)
    case mailboxUnknown(String)
    case automationDenied(String)
    case outcomeUnknown(String)
    case scriptFailed(String)
    case scriptFailedNumber(number: Int?, message: String)
    case sourceIsDraft(String)
    case ruleNotFound(String)
    case ruleAmbiguous(String)
    case ruleGrantBlocked(String)
    case rulePlistUnavailable(String)
    case templateNotFound(String)
    case templateExists(String)
    case templateUnreadable(String)
    case requestIDReused(String)
    case draftStateUncertain(String)

    /// Whether Mail provably did nothing: the Apple event was not permitted, or the script never compiled.
    var isProvablyNothing: Bool {
        switch self {
        case .automationDenied:
            return true
        case .scriptFailedNumber(let number, _):
            return number == nil
        default:
            return false
        }
    }

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .messageNotFound(let message):
            return "message_not_found: \(message)"
        case .referenceAmbiguous(let message):
            return "reference_ambiguous: \(message)"
        case .expectationFailed(let message):
            return "expectation_failed: \(message)"
        case .globalIDUnsupported:
            return
                "global id references (gid:) are refused: the Envelope index does not expose a message's global id, so a gid: reference cannot be checked before changing mail. Name the message by its @id from mail_messages_search instead. Nothing was changed."
        case .accountMismatch(let message):
            return "account_mismatch: \(message)"
        case .accountHasNoAddress(let message):
            return "account_has_no_address: \(message)"
        case .gmailLabelStore(let message):
            return "gmail_label_store: \(message)"
        case .superhumanMailbox(let message):
            return "superhuman_mailbox: \(message)"
        case .mailboxUnknown(let message):
            return "mailbox_unknown: \(message)"
        case .automationDenied(let message):
            return "automation_denied: \(message)"
        case .outcomeUnknown(let message):
            return "outcome_unknown: \(message)"
        case .scriptFailed(let message):
            return message
        case .scriptFailedNumber(_, let message):
            return message
        case .sourceIsDraft(let message):
            return "source_is_draft: \(message)"
        case .ruleNotFound(let message):
            return "rule_not_found: \(message)"
        case .ruleAmbiguous(let message):
            return "rule_ambiguous: \(message)"
        case .ruleGrantBlocked(let message):
            return "rule_not_writable: \(message)"
        case .rulePlistUnavailable(let message):
            return "rule_state_unavailable: \(message)"
        case .templateNotFound(let message):
            return "template_not_found: \(message)"
        case .templateExists(let message):
            return "template_exists: \(message)"
        case .templateUnreadable(let message):
            return "template_unreadable: \(message)"
        case .requestIDReused(let message):
            return "request_id_reused: \(message)"
        case .draftStateUncertain(let message):
            return "draft_state_uncertain: \(message)"
        }
    }
}

/// Message-ID text handling: the index column, and the header Mail carries.
enum MailMessageID {
    /// The comparison form: trimmed, angle brackets removed, lowercased.
    static func normalized(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<"), text.hasSuffix(">"), text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether the index text looks like an RFC 5322 Message-ID rather than the
    /// integer some Envelope schemas store in the same column.
    static func looksLikeHeader(_ raw: String) -> Bool {
        let normalized = normalized(raw)
        return normalized.contains("@")
            && !normalized.contains(where: { $0.isWhitespace })
            && normalized.count > 3
    }

    /// The first `name:` header of an RFC 822 source, unfolded, or nil.
    static func headerValue(in source: String, name: String) -> String? {
        var found: String?
        for rawLine in source.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                break
            }
            if rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t") {
                if found != nil {
                    found = (found ?? "") + " " + line
                }
                continue
            }
            if found != nil {
                break
            }
            if line.lowercased().hasPrefix(name.lowercased() + ":") {
                found = String(line.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        return found
    }
}

/// One message reference a write tool accepts.
enum MailMessageReference: Equatable {
    case envelopeID(Envelope.Message.Identifier)
    case rowID(Int64)
    case messageID(String)
    case globalID(String)

    /// Parses an @id, a bare row number, `mid:<Message-ID>`, or `gid:<n>`
    /// (parsed here so the load step can refuse it precisely).
    static func parse(_ token: String) throws -> MailMessageReference {
        let text = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw MailError.invalidArgument("a message id is empty")
        }
        if let identifier = Envelope.Message.Identifier(text) {
            return .envelopeID(identifier)
        }
        if text.hasPrefix("mid:") {
            let header = String(text.dropFirst(4))
            guard !header.isEmpty else {
                throw MailError.invalidArgument("mid: needs a Message-ID after it")
            }
            return .messageID(header)
        }
        if text.hasPrefix("gid:") {
            return .globalID(text)
        }
        if text.allSatisfy(\.isNumber), let rowID = Int64(text), rowID > 0 {
            return .rowID(rowID)
        }
        throw MailError.invalidArgument(
            "\(token) is not a message @id from mail_messages_search, a bare row number, or mid:<Message-ID>"
        )
    }
}

/// What a caller expects a message still to be, checked before any change.
///
/// The engine's `--expect` names `id` (the row) and `gid` (the global id).
/// Native expectations keep `id` — a row number or an @id — and add the checks
/// the Envelope record and Mail's candidates can answer: `mailbox` (an @id,
/// role, or name, resolved over the mailbox list), `messageID`, and `isRead`.
/// A `gid` expectation is refused outright: Envelope does not expose the
/// global id, so it cannot be checked, and an unchecked expectation must never
/// read as a passed one.
struct MailExpectation: Equatable {
    var rowID: Int64?
    var envelopeID: String?
    var mailboxToken: String?
    var messageID: String?
    var isRead: Bool?

    static func parse(_ value: Value) throws -> MailExpectation {
        guard let object = value.objectValue else {
            throw MailError.invalidArgument("each expect entry must be an object")
        }
        let allowed: Set<String> = ["id", "gid", "mailbox", "messageID", "isRead"]
        for key in object.keys.sorted() where !allowed.contains(key) {
            throw MailError.invalidArgument(
                "expect names \(key), which is not checked here. Use id, mailbox, messageID, or isRead."
            )
        }
        if object["gid"] != nil {
            throw MailWriteError.globalIDUnsupported
        }
        guard !object.isEmpty else {
            throw MailError.invalidArgument(
                "an expect entry names nothing; give id, mailbox, messageID, or isRead, or leave expect out"
            )
        }
        var expectation = MailExpectation()
        if let idValue = object["id"] {
            if let number = idValue.intValue {
                guard number >= 0 else {
                    throw MailError.invalidArgument("expect.id must not be negative")
                }
                expectation.rowID = Int64(number)
            } else if let string = idValue.stringValue {
                if let identifier = Envelope.Message.Identifier(string) {
                    expectation.envelopeID = string
                    expectation.rowID = identifier.rowID
                } else if string.allSatisfy(\.isNumber), let rowID = Int64(string) {
                    expectation.rowID = rowID
                } else {
                    throw MailError.invalidArgument(
                        "expect.id must be a row number or an @id from mail_messages_search"
                    )
                }
            } else {
                throw MailError.invalidArgument("expect.id has the wrong type")
            }
        }
        if let mailbox = object["mailbox"] {
            guard let string = mailbox.stringValue else {
                throw MailError.invalidArgument("expect.mailbox has the wrong type")
            }
            expectation.mailboxToken = string
        }
        if let messageID = object["messageID"] {
            guard let string = messageID.stringValue else {
                throw MailError.invalidArgument("expect.messageID has the wrong type")
            }
            expectation.messageID = string
        }
        if let isRead = object["isRead"] {
            guard let flag = isRead.boolValue else {
                throw MailError.invalidArgument("expect.isRead has the wrong type")
            }
            expectation.isRead = flag
        }
        return expectation
    }

    /// The mismatch detail against a fresh record, or nil when it still matches.
    func mismatch(snapshot: MailMessageSnapshot, mailboxes: [MailMailboxSnapshot]) -> String? {
        var problems: [String] = []
        if let rowID, rowID != snapshot.rowID {
            problems.append("expected id \(rowID), found row \(snapshot.rowID)")
        }
        if let envelopeID, envelopeID != snapshot.envelopeID {
            problems.append("expected @id \(envelopeID), found \(snapshot.envelopeID)")
        }
        if let isRead, isRead != snapshot.isRead {
            problems.append("expected isRead \(isRead), found \(snapshot.isRead)")
        }
        if let messageID {
            if let recorded = snapshot.messageID {
                if MailMessageID.normalized(recorded) != MailMessageID.normalized(messageID) {
                    problems.append("expected Message-ID \(messageID), found \(recorded)")
                }
            } else {
                problems.append("expected Message-ID \(messageID), but the index records none")
            }
        }
        if let token = mailboxToken {
            do {
                let resolution = try MailSearchScope.resolve(
                    account: nil,
                    mailbox: token,
                    mailboxes: mailboxes.map { $0.scopeRow() }
                )
                if let ids = resolution.mailboxRowIDs, !ids.contains(snapshot.mailboxRowID) {
                    problems.append("expected mailbox \(token), found \(snapshot.mailboxPathText)")
                }
            } catch {
                problems.append("expected mailbox \(token) does not resolve: \(error.localizedDescription)")
            }
        }
        return problems.isEmpty ? nil : problems.joined(separator: "; ")
    }
}

/// One mailbox as Tier D reads it from the index.
struct MailMailboxSnapshot: Sendable, Equatable {
    let rowID: Int64
    let store: String
    let idDescription: String
    let name: String?
    let url: String?
    let role: MailMailboxRole?
    let accountID: String?
    let accountEmail: String?

    init(
        rowID: Int64,
        store: String,
        name: String?,
        url: String?,
        role: MailMailboxRole?,
        accountID: String?,
        accountEmail: String?
    ) {
        self.rowID = rowID
        self.store = store
        self.idDescription = "\(store):\(rowID)"
        self.name = name
        self.url = url
        self.role = role
        self.accountID = accountID
        self.accountEmail = accountEmail
    }

    init(mailbox: Envelope.Mailbox) {
        self.init(
            rowID: mailbox.id.rowID,
            store: mailbox.id.store,
            name: mailbox.name,
            url: mailbox.url,
            role: mailbox.role,
            accountID: mailbox.account?.id,
            accountEmail: mailbox.account?.email
        )
    }

    func scopeRow() -> MailSearchScope.Row {
        MailSearchScope.Row(
            idDescription: idDescription,
            rowID: rowID,
            name: name,
            url: url,
            role: role,
            accountID: accountID,
            accountEmail: accountEmail
        )
    }
}

/// The mailbox path Mail scripting uses, derived from the index's mailbox URL.
///
/// Ported from MailCTL's `_mailbox_path` (engine/writes.py, Federico Viticci,
/// MIT licensed): the URL's path parts, percent-decoded, joined by `/`. Native
/// adds the file-URL case the engine's host reads from its own account records:
/// a file mailbox's URL sits under the store version folder and its account
/// folder, both dropped here, and a trailing `.mbox` is stripped.
enum MailMailboxPath {
    static func parts(url: String?, name: String?, versionURL: URL?) -> [String] {
        guard let url, let parsed = URL(string: url) else {
            return name.map { [$0] } ?? []
        }
        if parsed.isFileURL, let versionURL {
            let path = parsed.standardizedFileURL.pathComponents
            let prefix = versionURL.standardizedFileURL.pathComponents
            if path.count > prefix.count + 1, Array(path.prefix(prefix.count)) == prefix {
                let rest = path.dropFirst(prefix.count + 1).map(stripMboxSuffix)
                return Array(rest)
            }
        }
        var components = parsed.pathComponents.filter { $0 != "/" }
        if let last = components.indices.last {
            components[last] = stripMboxSuffix(components[last])
        }
        return components.isEmpty ? name.map { [$0] } ?? [] : components
    }

    static func stripMboxSuffix(_ component: String) -> String {
        guard component.lowercased().hasSuffix(".mbox") else { return component }
        return String(component.dropLast(5))
    }

    /// Ported from MailCTL by Federico Viticci (MIT licensed): the Superhuman
    /// container and state-label names (engine/writes.py `_is_superhuman`).
    static let superhumanContainer = "[Superhuman]"
    static let superhumanStateNames: Set<String> = ["Is Snoozed", "Muted", "Backlog Cleared", "Handle Later"]

    static func isSuperhuman(pathText: String) -> Bool {
        if pathText.contains(superhumanContainer) {
            return true
        }
        let leaf = pathText.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return superhumanStateNames.contains(leaf)
    }

    /// Whether any path level is Gmail's system folder.
    static func isGmailPath(_ parts: [String]) -> Bool {
        parts.contains { $0.lowercased() == "[gmail]" }
    }

    /// Whether an email address is a Gmail address.
    static func isGmailEmail(_ email: String?) -> Bool {
        guard let email else { return false }
        let domain = email.rsplit(separator: "@").last?.lowercased() ?? ""
        return domain == "gmail.com" || domain == "googlemail.com"
    }
}

extension String {
    fileprivate func rsplit(separator: Character) -> [String] {
        split(separator: separator, omittingEmptySubsequences: false).map(String.init)
    }
}

/// One index message as Tier D writes read it, with its home mailbox resolved.
struct MailMessageSnapshot: Sendable, Equatable {
    let envelopeID: String
    let store: String
    let rowID: Int64
    let mailboxRowID: Int64
    let mailboxURL: String?
    let subject: String?
    let sender: String?
    let date: Date
    let isRead: Bool
    let messageID: String?
    let accountID: String?
    let accountEmail: String?
    let mailboxName: String?
    let mailboxRole: MailMailboxRole?
    let mailboxPathParts: [String]

    var mailboxPathText: String { mailboxPathParts.joined(separator: "/") }
    var subjectText: String { subject ?? "" }

    init(
        envelopeID: String,
        store: String,
        rowID: Int64,
        mailboxRowID: Int64,
        mailboxURL: String? = nil,
        subject: String? = nil,
        sender: String? = nil,
        date: Date,
        isRead: Bool,
        messageID: String? = nil,
        accountID: String? = nil,
        accountEmail: String? = nil,
        mailboxName: String? = nil,
        mailboxRole: MailMailboxRole? = nil,
        mailboxPathParts: [String] = []
    ) {
        self.envelopeID = envelopeID
        self.store = store
        self.rowID = rowID
        self.mailboxRowID = mailboxRowID
        self.mailboxURL = mailboxURL
        self.subject = subject
        self.sender = sender
        self.date = date
        self.isRead = isRead
        self.messageID = messageID
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.mailboxName = mailboxName
        self.mailboxRole = mailboxRole
        self.mailboxPathParts = mailboxPathParts
    }

    init(message: Envelope.Message, mailboxRow: MailMailboxSnapshot, versionURL: URL) {
        self.init(
            envelopeID: message.id.description,
            store: message.id.store,
            rowID: message.id.rowID,
            mailboxRowID: message.id.mailboxID,
            mailboxURL: message.mailboxURL,
            subject: message.subject,
            sender: message.sender,
            date: message.date,
            isRead: message.isRead,
            messageID: message.messageID,
            accountID: mailboxRow.accountID,
            accountEmail: mailboxRow.accountEmail,
            mailboxName: mailboxRow.name,
            mailboxRole: mailboxRow.role,
            mailboxPathParts: MailMailboxPath.parts(
                url: mailboxRow.url ?? message.mailboxURL,
                name: mailboxRow.name,
                versionURL: versionURL
            )
        )
    }

    /// The identity a draft request record keeps for its source message:
    /// the account, and the Message-ID when the index records a header,
    /// else the row — a moved message keeps its Message-ID but not its row,
    /// and without a global id there is no stronger key (see the header note).
    var sourceKey: String {
        let account = (accountID ?? accountEmail ?? "").lowercased()
        if let messageID, MailMessageID.looksLikeHeader(messageID) {
            return "\(account)|\(MailMessageID.normalized(messageID))"
        }
        return "\(account)|row:\(rowID)"
    }
}

/// The index facts one multi-message write resolved before Mail is asked.
struct MailWriteContext: Sendable {
    let snapshots: [MailMessageSnapshot]
    let mailboxes: [MailMailboxSnapshot]
    /// The store version folder, so file-mailbox URLs resolve to scripting paths.
    var versionURL: URL?
}

/// One resolved move or archive destination.
struct MailDestination: Sendable, Equatable {
    let mailboxRowID: Int64
    let idDescription: String
    let accountID: String?
    let accountEmail: String?
    let pathParts: [String]

    var pathText: String { pathParts.joined(separator: "/") }
    var leaf: String { pathParts.last ?? "" }

    init(row: MailMailboxSnapshot, versionURL: URL?) {
        self.mailboxRowID = row.rowID
        self.idDescription = row.idDescription
        self.accountID = row.accountID
        self.accountEmail = row.accountEmail
        self.pathParts = MailMailboxPath.parts(url: row.url, name: row.name, versionURL: versionURL)
    }
}

/// The change a multi-message write makes.
enum MailChangeAction: Equatable {
    case archive(mailboxToken: String?)
    case move(mailboxToken: String)
    case setFlagged(Bool)
    case setRead(Bool)

    var verb: String {
        switch self {
        case .archive:
            return "archive"
        case .move:
            return "move"
        case .setFlagged(true):
            return "flag"
        case .setFlagged(false):
            return "unflag"
        case .setRead(true):
            return "mark-read"
        case .setRead(false):
            return "mark-unread"
        }
    }

    var scriptAction: String {
        switch self {
        case .archive, .move:
            return "move"
        case .setFlagged(true):
            return "flag"
        case .setFlagged(false):
            return "unflag"
        case .setRead(true):
            return "read"
        case .setRead(false):
            return "unread"
        }
    }

    var isMove: Bool {
        switch self {
        case .archive, .move:
            return true
        case .setFlagged, .setRead:
            return false
        }
    }
}

/// Bounded newest-first scans of the index for references the store cannot
/// look up directly (a bare row number, a `mid:` Message-ID). The cap is
/// reported in refusals, so a miss past it reads as "not in the first N",
/// never as "does not exist".
enum MailStoreScan {
    static let cap = 5000

    static func messages(
        store: Envelope.Store,
        matching: (Envelope.Message) -> Bool
    ) async throws -> [Envelope.Message] {
        var request = Envelope.Message.FetchRequest(limit: 100)
        var collected: [Envelope.Message] = []
        var scanned = 0
        while scanned < cap {
            let page = try await store.search(request)
            scanned += page.records.count
            collected.append(contentsOf: page.records.filter(matching))
            guard let cursor = page.nextCursor, !page.records.isEmpty else { break }
            request.cursor = cursor
        }
        return collected
    }
}

/// Address extraction and validation, over plain strings so tests need no store.
enum MailAddressing {
    /// The address inside `Name <address>`, else the trimmed text itself
    /// (its last whitespace-separated token when that token carries an `@`).
    static func extract(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = text.firstIndex(of: "<"), let close = text.lastIndex(of: ">"), open < close {
            return String(text[text.index(after: open) ..< close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let atToken = text.split(separator: " ").last(where: { $0.contains("@") }) {
            return String(atToken)
        }
        return text
    }

    static func equal(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return extract(lhs).lowercased() == extract(rhs).lowercased()
    }

    /// Whether the text names one usable address, as the engine's `_addresses`
    /// checks (engine/drafts.py): an `@` with text on both sides, no control
    /// characters or line breaks anywhere in what was given.
    static func isValidAddress(_ raw: String) -> Bool {
        let control = CharacterSet.controlCharacters
        guard !raw.unicodeScalars.contains(where: control.contains) else { return false }
        let address = extract(raw)
        guard address.contains("@"), !address.hasPrefix("@"), !address.hasSuffix("@") else { return false }
        guard !address.contains(where: { $0.isWhitespace }) else { return false }
        let sides = address.split(separator: "@", omittingEmptySubsequences: false)
        return sides.count == 2 && sides.allSatisfy { !$0.isEmpty }
    }

    /// Validates a recipient list, naming the field in the refusal.
    static func validated(_ values: [String], field: String) throws -> [String] {
        try values.map { value in
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidAddress(text) else {
                throw MailError.invalidArgument("\(text) is not an email address (\(field)).")
            }
            return text
        }
    }
}

/// One Mail account as scripting reports it.
struct MailScriptAccount: Sendable, Equatable {
    static let fieldCount = 4

    let name: String
    let id: String
    let addresses: [String]
    let accountType: String

    /// Reads the `listAccounts` handler's flat answer: name, id, addresses
    /// joined by newlines, and account type, per account.
    static func list(from fields: [String]) throws -> [MailScriptAccount] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected account answer")
        }
        var accounts: [MailScriptAccount] = []
        for start in stride(from: 0, to: fields.count, by: fieldCount) {
            var addresses: [String] = []
            for piece in fields[start + 2].split(separator: "\n", omittingEmptySubsequences: false) {
                if !piece.isEmpty {
                    addresses.append(String(piece))
                }
            }
            accounts.append(
                MailScriptAccount(
                    name: fields[start],
                    id: fields[start + 1],
                    addresses: addresses,
                    accountType: fields[start + 3]
                )
            )
        }
        return accounts
    }
}

/// Mapping index accounts onto scripting accounts, and caller tokens onto either.
enum MailScriptAccounts {
    /// The scripting account an index account names: by email first (any
    /// address Mail lists for the account), then by the account id Mail
    /// records. With neither recorded, the local account is the only match
    /// that can be meant. Ambiguity refuses rather than picking.
    static func match(indexAccountID: String?, email: String?, in rows: [MailScriptAccount]) throws -> MailScriptAccount
    {
        if let email {
            let matches = rows.filter { row in
                row.addresses.contains { $0.lowercased() == email.lowercased() }
            }
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw MailWriteError.accountMismatch(
                    "The address \(email) is listed by more than one Mail account (\(matches.map(\.name).joined(separator: ", "))), so the account cannot be told apart. Nothing was changed."
                )
            }
        }
        if let indexAccountID {
            let matches = rows.filter { $0.id.lowercased() == indexAccountID.lowercased() }
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw MailWriteError.accountMismatch(
                    "More than one Mail account carries the index account id \(indexAccountID). Nothing was changed."
                )
            }
        }
        if indexAccountID == nil, email == nil {
            let local = rows.filter { $0.name == "On My Mac" }
            if local.count == 1 {
                return local[0]
            }
        }
        let known = rows.map { row in
            row.addresses.first.map { "\(row.name) (\($0))" } ?? row.name
        }
        throw MailWriteError.accountMismatch(
            "Mail's accounts do not include the account the index names (\(indexAccountID ?? email ?? "unknown")). Mail knows: \(known.joined(separator: ", ")). Nothing was changed."
        )
    }

    /// The scripting account a caller token names, exactly (name, id, or one
    /// of its addresses) first, then by a unique substring. Used where the
    /// engine resolves `--account` against host accounts (drafts, mailbox
    /// creation): refused when unknown or ambiguous.
    static func matchToken(_ token: String, in rows: [MailScriptAccount]) throws -> MailScriptAccount {
        let needle = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            throw MailError.invalidArgument("an account is required")
        }
        func names(_ row: MailScriptAccount) -> [String] {
            ([row.name, row.id] + row.addresses).map { $0.lowercased() }
        }
        let exact = rows.filter { names($0).contains(needle) }
        let pool = exact.isEmpty ? rows.filter { names($0).contains(where: { $0.contains(needle) }) } : exact
        guard let only = pool.first else {
            throw MailWriteError.accountMismatch(
                "unknown account: \(token). Mail knows: \(rows.map(\.name).joined(separator: ", "))."
            )
        }
        guard pool.count == 1 else {
            throw MailWriteError.accountMismatch(
                "\(token) names more than one account (\(pool.map(\.name).joined(separator: ", "))). Give the account's name, id, or full address."
            )
        }
        return only
    }

    /// Whether a caller token names this scripting account (exact name, id, or address).
    static func tokenMatches(_ token: String, account: MailScriptAccount) -> Bool {
        let needle = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ([account.name, account.id] + account.addresses).map { $0.lowercased() }.contains(needle)
    }
}

/// One message as Mail scripting reports it, in the home mailbox.
struct MailCandidate: Sendable, Equatable {
    static let fieldCount = 11

    let mailID: Int64
    let subject: String
    let senderAddress: String
    let date: Date
    let isRead: Bool
    let isFlagged: Bool

    /// Reads the `messageRows` handler's flat answer: id, subject, sender
    /// address, received year/month/day/hour/minute/second, read status,
    /// flagged status, per message.
    static func list(from fields: [String]) throws -> [MailCandidate] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected message answer")
        }
        return try stride(from: 0, to: fields.count, by: fieldCount).map { start in
            guard let mailID = Int64(fields[start]),
                let year = Int(fields[start + 3]), let month = Int(fields[start + 4]),
                let day = Int(fields[start + 5]), let hour = Int(fields[start + 6]),
                let minute = Int(fields[start + 7]), let second = Int(fields[start + 8]),
                let date = Calendar.current.date(
                    from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
                )
            else {
                throw MailWriteError.scriptFailed("Mail returned a message row that could not be read")
            }
            return MailCandidate(
                mailID: mailID,
                subject: fields[start + 1],
                senderAddress: fields[start + 2],
                date: date,
                isRead: fields[start + 9] == "true",
                isFlagged: fields[start + 10] == "true"
            )
        }
    }

    /// Whether this candidate is the index record by the fallback triple:
    /// subject exactly, sender address case-insensitively, received second.
    func matches(_ snapshot: MailMessageSnapshot) -> Bool {
        subject == snapshot.subjectText
            && MailAddressing.equal(senderAddress, snapshot.sender)
            && abs(date.timeIntervalSince(snapshot.date)) <= 1
    }
}

/// The outcome of resolving one index record to one Mail message.
enum MailResolution: Equatable {
    case resolved(mailID: Int64, tier: String)
    case ambiguous(String)
    case notFound(String)
    case mismatch(String)
}

/// Pure resolution over candidates Mail scripting already listed.
///
/// Tiers, strongest first: the row number Mail and the index share, verified
/// against the record's subject, sender, and second (and its Message-ID
/// header when the index records one and the header was fetched); a unique
/// Message-ID header match among exact date/sender/subject matches; then a
/// unique exact triple. Anything else refuses with the reason.
enum MailResolver {
    static func resolve(
        snapshot: MailMessageSnapshot,
        byID: [MailCandidate],
        byTriple: [MailCandidate],
        headers: [Int64: String]
    ) -> MailResolution {
        let idHits = byID.filter { $0.mailID == snapshot.rowID }
        if idHits.count > 1 {
            return .ambiguous(
                "Mail reports \(idHits.count) messages with id \(snapshot.rowID) in \(snapshot.mailboxPathText), so the row the index names cannot be told apart. Nothing was changed."
            )
        }
        if let hit = idHits.first {
            guard hit.matches(snapshot) else {
                return .mismatch(
                    "Mail's message \(snapshot.rowID) is \"\(hit.subject)\" from \(hit.senderAddress), but the index record \(snapshot.envelopeID) is \"\(snapshot.subjectText)\" from \(snapshot.sender ?? "an unknown sender"). The message may have moved or changed; read it again before writing. Nothing was changed."
                )
            }
            if MailMessageID.looksLikeHeader(snapshot.messageID ?? ""),
                let header = headers[hit.mailID], !header.isEmpty,
                MailMessageID.normalized(header) != MailMessageID.normalized(snapshot.messageID ?? "")
            {
                return .mismatch(
                    "Mail's message \(snapshot.rowID) carries Message-ID \(header), but the index record carries \(snapshot.messageID ?? ""). Nothing was changed."
                )
            }
            return .resolved(mailID: hit.mailID, tier: "id")
        }

        let triple = byTriple.filter { $0.matches(snapshot) }
        if MailMessageID.looksLikeHeader(snapshot.messageID ?? "") {
            let expected = MailMessageID.normalized(snapshot.messageID ?? "")
            let withHeader = triple.filter { !(headers[$0.mailID] ?? "").isEmpty }
            let hits = withHeader.filter { MailMessageID.normalized(headers[$0.mailID] ?? "") == expected }
            if hits.count == 1 {
                return .resolved(mailID: hits[0].mailID, tier: "message-id")
            }
            if hits.count > 1 {
                return .ambiguous(
                    "\(hits.count) messages in \(snapshot.mailboxPathText) carry Message-ID \(snapshot.messageID ?? "") and match the index record's date, sender, and subject. Name the message by its @id from a search scoped to that mailbox. Nothing was changed."
                )
            }
            if !triple.isEmpty, withHeader.count == triple.count {
                return .mismatch(
                    "No message matching the index record's date, sender, and subject carries its Message-ID (\(snapshot.messageID ?? "")). Nothing was changed."
                )
            }
        }
        if triple.count == 1 {
            return .resolved(mailID: triple[0].mailID, tier: "date-sender-subject")
        }
        if triple.count > 1 {
            return .ambiguous(
                "\(triple.count) messages in \(snapshot.mailboxPathText) match the index record's date, sender, and subject exactly, so Mail cannot be asked for one of them precisely. Nothing was changed."
            )
        }
        return .notFound(
            "Mail has no message \(snapshot.rowID) (\"\(snapshot.subjectText)\") in \(snapshot.mailboxPathText). It may have moved or not yet been downloaded; search again before writing. Nothing was changed."
        )
    }
}

/// Runs the script that changes the Mail app.
///
/// The Mail service uses Mail.app through `NSAppleScript`, as Notes uses the
/// Notes app; tests use a stand-in that sends nothing. The script source is
/// fixed (`MailScript.source`): every caller-supplied value travels as a
/// subroutine argument, never as interpolated script text.
protocol MailScriptRunning: Sendable {
    /// Runs `subroutine` of the script `source`, and returns the strings of the list that it returns.
    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String]
}

/// Runs the script in the Mail app, which asks the person to allow it the first time.
struct AppleMailScriptRunner: MailScriptRunning {
    /// The strings of a list reply, as `AppleNotesScriptRunner.strings(of:)` reads them.
    static func strings(of result: NSAppleEventDescriptor) -> [String] {
        guard result.descriptorType == typeAEList else { return [] }
        return (0 ..< result.numberOfItems).map { result.atIndex($0 + 1)?.stringValue ?? "" }
    }

    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
        do {
            let result = try await NSAppleScript.execute(source, calling: subroutine, in: "com.apple.mail")
            return Self.strings(of: result)
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) {
                throw MailWriteError.automationDenied(
                    "macOS did not permit iMCP+ to control Mail. Allow it in System Settings > Privacy & Security > Automation. Nothing was changed."
                )
            }
            throw MailWriteError.scriptFailedNumber(
                number: error.number,
                message: "Mail scripting failed: \(error.message)"
            )
        }
    }
}

/// The fixed AppleScript Tier D runs, and the subroutine calls into it.
///
/// One script, handlers per verb, values always as arguments. Mailbox paths
/// travel as one `/`-joined string the script walks level by level. Handlers
/// return flat string lists in the fixed widths the Swift readers expect,
/// mirroring the Notes scripting layer.
///
/// Not live-verified (no Mail.app call was made for this slice): the reply
/// verb's `reply to all` parameter spelling, the forward verb, outgoing
/// message creation, and recipient/attachment element names follow Mail's
/// scripting dictionary as the engine's host uses them; live verification
/// belongs to the approved #13 run.
enum MailScript {
    static let source = #"""
        on splitText(theText, theDelimiter)
            set oldDelimiters to AppleScript's text item delimiters
            set AppleScript's text item delimiters to theDelimiter
            set theItems to text items of theText
            set AppleScript's text item delimiters to oldDelimiters
            return theItems
        end splitText

        on joinText(theItems, theDelimiter)
            set oldDelimiters to AppleScript's text item delimiters
            set AppleScript's text item delimiters to theDelimiter
            set theText to theItems as text
            set AppleScript's text item delimiters to oldDelimiters
            return theText
        end joinText

        on trimText(theText)
            set theText to theText as text
            repeat while (count of theText) > 0 and (character 1 of theText is " " or character 1 of theText is tab)
                set theText to text 2 thru -1 of theText
            end repeat
            repeat while (count of theText) > 0 and (last character of theText is " " or last character of theText is tab)
                set theText to text 1 thru -2 of theText
            end repeat
            return theText
        end trimText

        on mailboxOf(accountName, pathText)
            tell application "Mail"
                set cur to account accountName
                if pathText is not "" then
                    repeat with partName in my splitText(pathText, "/")
                        set cur to mailbox (partName as text) of cur
                    end repeat
                end if
                return cur
            end tell
        end mailboxOf

        on senderAddressOf(theMessage)
            tell application "Mail"
                try
                    set s to sender of theMessage
                on error
                    return ""
                end try
                if s is missing value then return ""
                set s to s as text
                set lt to offset of "<" in s
                if lt > 0 then
                    set gt to offset of ">" in s
                    if gt > lt then return text (lt + 1) thru (gt - 1) of s
                end if
                return s
            end tell
        end senderAddressOf

        on subjectOf(theMessage)
            tell application "Mail"
                try
                    if subject of theMessage is not missing value then return subject of theMessage as text
                end try
                return ""
            end tell
        end subjectOf

        on normalizeMessageID(theText)
            set t to my trimText(theText as text)
            if (count of t) > 1 and character 1 of t is "<" and last character of t is ">" then
                set t to my trimText(text 2 thru -2 of t)
            end if
            return t
        end normalizeMessageID

        on headerValue(src, headerName)
            set result to ""
            set collecting to false
            if src is missing value then return ""
            repeat with para in paragraphs of (src as text)
                set para to para as text
                if para is "" then exit repeat
                set firstChar to character 1 of para
                if firstChar is " " or firstChar is tab then
                    if collecting then set result to result & " " & my trimText(para)
                else if para starts with headerName & ":" then
                    set collecting to true
                    set result to my trimText(text ((count of headerName) + 2) thru -1 of para)
                else
                    set collecting to false
                end if
            end repeat
            return result
        end headerValue

        on checkMessage(theMessage, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
            tell application "Mail"
                set foundSubject to my subjectOf(theMessage)
                set foundSender to my senderAddressOf(theMessage)
                set ok to true
                if foundSubject is not expSubject then set ok to false
                if foundSender is not expSender then set ok to false
                set d to date received of theMessage
                if (year of d) is not (expYear as integer) then set ok to false
                if (month of d) is not (expMonth as integer) then set ok to false
                if (day of d) is not (expDay as integer) then set ok to false
                if (hours of d) is not (expHour as integer) then set ok to false
                if (minutes of d) is not (expMinute as integer) then set ok to false
                if (seconds of d) is not (expSecond as integer) then set ok to false
                if expMessageID is not "" then
                    set src to ""
                    try
                        set src to source of theMessage
                    end try
                    if src is missing value then set src to ""
                    if my normalizeMessageID(my headerValue(src, "Message-ID")) is not my normalizeMessageID(expMessageID) then set ok to false
                end if
                if ok then
                    return {"true", foundSubject, foundSender}
                else
                    return {"false", foundSubject, foundSender}
                end if
            end tell
        end checkMessage

        on listAccounts()
            tell application "Mail"
                set out to {}
                repeat with acct in every account
                    set addrs to ""
                    try
                        repeat with a in email addresses of acct
                            if addrs is not "" then set addrs to addrs & "\n"
                            set addrs to addrs & (a as text)
                        end repeat
                    end try
                    set acctId to ""
                    try
                        set acctId to id of acct as text
                    end try
                    set acctType to ""
                    try
                        set acctType to (account type of acct) as text
                    end try
                    set end of out to name of acct
                    set end of out to acctId
                    set end of out to addrs
                    set end of out to acctType
                end repeat
                return out
            end tell
        end listAccounts

        on messageRows(accountName, pathText, modeText, arg1, arg2)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                if modeText is "id" then
                    set hits to every message of mb whose id is (arg1 as integer)
                else
                    set hits to every message of mb whose subject is arg1 and sender contains arg2
                end if
                set out to {}
                repeat with m in hits
                    try
                        set d to date received of m
                        set end of out to (id of m) as text
                        set end of out to my subjectOf(m)
                        set end of out to my senderAddressOf(m)
                        set end of out to (year of d) as text
                        set end of out to (month of d) as text
                        set end of out to (day of d) as text
                        set end of out to (hours of d) as text
                        set end of out to (minutes of d) as text
                        set end of out to (seconds of d) as text
                        set end of out to (read status of m) as text
                        set end of out to (flagged status of m) as text
                    end try
                end repeat
                return out
            end tell
        end messageRows

        on messageSource(accountName, pathText, idText)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return {""}
                set src to ""
                try
                    set src to source of item 1 of hits
                end try
                if src is missing value then set src to ""
                return {src as text}
            end tell
        end messageSource

        on applyToMessage(accountName, pathText, idText, actionText, destAccountName, destPathText, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return {"notfound", "", "", "", "", "", ""}
                set m to item 1 of hits
                set chk to my checkMessage(m, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
                set readBefore to (read status of m) as text
                set flaggedBefore to (flagged status of m) as text
                set leafBefore to ""
                try
                    set leafBefore to name of mailbox of m
                end try
                if (item 1 of chk) is "false" then
                    return {"mismatch", idText, item 2 of chk, item 3 of chk, readBefore, flaggedBefore, leafBefore}
                end if
                if actionText is "flag" then
                    set flagged status of m to true
                else if actionText is "unflag" then
                    set flagged status of m to false
                else if actionText is "read" then
                    set read status of m to true
                else if actionText is "unread" then
                    set read status of m to false
                else if actionText is "move" then
                    set dest to my mailboxOf(destAccountName, destPathText)
                    set mailbox of m to dest
                end if
                set readAfter to readBefore
                set flaggedAfter to flaggedBefore
                set leafAfter to leafBefore
                try
                    set readAfter to (read status of m) as text
                end try
                try
                    set flaggedAfter to (flagged status of m) as text
                end try
                try
                    set leafAfter to name of mailbox of m
                end try
                if actionText is "move" and leafAfter is leafBefore then
                    set parts to my splitText(destPathText, "/")
                    if (count of parts) > 0 then set leafAfter to last item of parts as text
                end if
                return {"ok", idText, item 2 of chk, item 3 of chk, readAfter, flaggedAfter, leafAfter}
            end tell
        end applyToMessage

        on createMailbox(accountName, pathText)
            tell application "Mail"
                set cur to account accountName
                set parts to my splitText(pathText, "/")
                set wasCreated to false
                set indexOfPart to 1
                repeat with partName in parts
                    set partNameText to partName as text
                    set exists to false
                    try
                        set testMb to mailbox partNameText of cur
                        set exists to true
                    end try
                    if exists then
                        set cur to mailbox partNameText of cur
                        if indexOfPart is (count of parts) then set wasCreated to false
                    else
                        set cur to make new mailbox at end of mailboxes of cur with properties {name:partNameText}
                        if indexOfPart is (count of parts) then set wasCreated to true
                    end if
                    set indexOfPart to indexOfPart + 1
                end repeat
                if wasCreated then
                    return {"created", name of cur}
                else
                    return {"exists", name of cur}
                end if
            end tell
        end createMailbox

        on addRecipients(theMessage, toList, ccList, bccList)
            tell application "Mail"
                repeat with a in toList
                    make new to recipient at end of to recipients of theMessage with properties {address:(a as text)}
                end repeat
                repeat with a in ccList
                    make new cc recipient at end of cc recipients of theMessage with properties {address:(a as text)}
                end repeat
                repeat with a in bccList
                    make new bcc recipient at end of bcc recipients of theMessage with properties {address:(a as text)}
                end repeat
            end tell
        end addRecipients

        on attachFiles(theMessage, attachPaths)
            tell application "Mail"
                repeat with p in attachPaths
                    make new attachment at end of attachments of theMessage with properties {file name:(POSIX file (p as text))}
                end repeat
            end tell
        end attachFiles

        on outgoingFields(theMessage)
            tell application "Mail"
                set subj to my subjectOf(theMessage)
                set bodyText to ""
                try
                    if content of theMessage is not missing value then set bodyText to content of theMessage as text
                end try
                set sndr to ""
                try
                    if sender of theMessage is not missing value then set sndr to sender of theMessage as text
                end try
                set tos to {}
                try
                    repeat with r in to recipients of theMessage
                        set end of tos to address of r
                    end repeat
                end try
                set ccs to {}
                try
                    repeat with r in cc recipients of theMessage
                        set end of ccs to address of r
                    end repeat
                end try
                set bccs to {}
                try
                    repeat with r in bcc recipients of theMessage
                        set end of bccs to address of r
                    end repeat
                end try
                set atts to {}
                try
                    repeat with at in attachments of theMessage
                        set attName to ""
                        try
                            set attName to name of at
                        end try
                        if attName is "" then
                            try
                                set attName to (file name of at) as text
                            end try
                        end if
                        set end of atts to attName
                    end repeat
                end try
                set src to ""
                try
                    if source of theMessage is not missing value then set src to source of theMessage as text
                end try
                return {subj, bodyText, sndr, my joinText(tos, "\n"), my joinText(ccs, "\n"), my joinText(bccs, "\n"), my joinText(atts, "\n"), src}
            end tell
        end outgoingFields

        on makeDraft(subjectText, contentText, senderAddress, toList, ccList, bccList, attachPaths)
            tell application "Mail"
                set m to make new outgoing message with properties {subject:subjectText, content:contentText, visible:false}
                if senderAddress is not "" then
                    try
                        set sender of m to senderAddress
                    end try
                end if
                my addRecipients(m, toList, ccList, bccList)
                my attachFiles(m, attachPaths)
                set f to my outgoingFields(m)
                return {"ok"} & f
            end tell
        end makeDraft

        on removeRecipients(theMessage, excludeList)
            tell application "Mail"
                repeat with ex in excludeList
                    set exText to ex as text
                    set doomed to {}
                    try
                        repeat with r in to recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    try
                        repeat with r in cc recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    try
                        repeat with r in bcc recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    repeat with r in doomed
                        try
                            delete r
                        end try
                    end repeat
                end repeat
            end tell
        end removeRecipients

        on findMessage(accountName, pathText, idText)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return missing value
                return item 1 of hits
            end tell
        end findMessage

        on replyDraft(accountName, pathText, idText, replyAllFlag, excludeList, contentText, ccList, bccList, attachPaths)
            tell application "Mail"
                set orig to my findMessage(accountName, pathText, idText)
                if orig is missing value then return {"notfound", "", "", "", "", "", "", "", ""}
                if replyAllFlag then
                    set m to reply orig reply to all true
                else
                    set m to reply orig
                end if
                try
                    set visible of m to false
                end try
                set content of m to contentText
                if replyAllFlag then my removeRecipients(m, excludeList)
                my addRecipients(m, {}, ccList, bccList)
                my attachFiles(m, attachPaths)
                set f to my outgoingFields(m)
                return {"ok"} & f
            end tell
        end replyDraft

        on forwardDraft(accountName, pathText, idText, toList, ccList, bccList, attachPaths, setContentFlag, contentText)
            tell application "Mail"
                set orig to my findMessage(accountName, pathText, idText)
                if orig is missing value then return {"notfound", "", "", "", "", "", "", "", ""}
                set m to forward orig
                try
                    set visible of m to false
                end try
                if setContentFlag then set content of m to contentText
                my addRecipients(m, toList, ccList, bccList)
                my attachFiles(m, attachPaths)
                set f to my outgoingFields(m)
                return {"ok"} & f
            end tell
        end forwardDraft
        """#

    static func listAccounts() -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("listAccounts", [])
    }

    static func messageRows(account: String, path: String, mode: String, arg1: String, arg2: String)
        -> NSAppleScript.Subroutine
    {
        NSAppleScript.Subroutine(
            "messageRows",
            [.string(account), .string(path), .string(mode), .string(arg1), .string(arg2)]
        )
    }

    static func messageSource(account: String, path: String, id: Int64) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("messageSource", [.string(account), .string(path), .string(String(id))])
    }

    static func apply(
        account: String,
        path: String,
        id: Int64,
        action: String,
        destinationAccount: String,
        destinationPath: String,
        snapshot: MailMessageSnapshot
    ) -> NSAppleScript.Subroutine {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: snapshot.date
        )
        let header = snapshot.messageID.flatMap { MailMessageID.looksLikeHeader($0) ? $0 : nil } ?? ""
        return NSAppleScript.Subroutine(
            "applyToMessage",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .string(action),
                .string(destinationAccount),
                .string(destinationPath),
                .string(snapshot.subjectText),
                .string(MailAddressing.extract(snapshot.sender ?? "")),
                .string(String(components.year ?? 0)),
                .string(String(components.month ?? 0)),
                .string(String(components.day ?? 0)),
                .string(String(components.hour ?? 0)),
                .string(String(components.minute ?? 0)),
                .string(String(components.second ?? 0)),
                .string(header),
            ]
        )
    }

    static func createMailbox(account: String, path: String) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("createMailbox", [.string(account), .string(path)])
    }

    static func makeDraft(
        subject: String,
        content: String,
        sender: String,
        to: [String],
        cc: [String],
        bcc: [String],
        attachments: [String]
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "makeDraft",
            [
                .string(subject),
                .string(content),
                .string(sender),
                .strings(to),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
            ]
        )
    }

    static func reply(
        account: String,
        path: String,
        id: Int64,
        replyAll: Bool,
        exclude: [String],
        content: String,
        cc: [String],
        bcc: [String],
        attachments: [String]
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "replyDraft",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .boolean(replyAll),
                .strings(exclude),
                .string(content),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
            ]
        )
    }

    static func forward(
        account: String,
        path: String,
        id: Int64,
        to: [String],
        cc: [String],
        bcc: [String],
        attachments: [String],
        setContent: Bool,
        content: String
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "forwardDraft",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .strings(to),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
                .boolean(setContent),
                .string(content),
            ]
        )
    }
}

/// One saved draft as Mail scripting reads it back: the `outgoingFields`
/// handler's answer behind a status word.
struct MailOutgoingReadBack: Equatable {
    let subject: String
    let content: String
    let sender: String
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let attachmentNames: [String]
    let source: String

    static func parse(fields: [String]) throws -> MailOutgoingReadBack {
        guard fields.count == 9 else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected draft answer")
        }
        func lines(_ text: String) -> [String] {
            text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        }
        return MailOutgoingReadBack(
            subject: fields[1],
            content: fields[2],
            sender: fields[3],
            to: lines(fields[4]),
            cc: lines(fields[5]),
            bcc: lines(fields[6]),
            attachmentNames: lines(fields[7]),
            source: fields[8]
        )
    }

    /// Whether a recipient list matches what was asked, by address.
    static func recipientsMatch(_ readBack: [String], expected: [String]) -> Bool {
        Set(readBack.map { MailAddressing.extract($0).lowercased() })
            == Set(expected.map { MailAddressing.extract($0).lowercased() })
    }

    /// Content equality with Mail's trailing-whitespace normalisation forgiven.
    static func contentMatches(_ readBack: String, expected: String) -> Bool {
        readBack.trimmingCharacters(in: .whitespacesAndNewlines)
            == expected.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The multi-message writes (archive, move, flag, mark read), orchestrated:
/// resolve every message and check every expectation before Mail is asked to
/// change anything, then change and read back, one message at a time.
enum MailMessageWrites {
    /// Runs one multi-message change and returns the engine-shaped tally payload.
    ///
    /// Whole-call refusals (expectations, Gmail and Superhuman refusals,
    /// ambiguous or missing messages, account mismatch) throw before any
    /// changing script runs. Per-message outcomes after that — including a
    /// script that fails once Mail may have acted — ride in the payload rows.
    static func change(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext,
        action: MailChangeAction,
        accountToken: String?,
        expectations: [MailExpectation]?,
        rereadIsRead: (MailMessageSnapshot) async -> Bool?,
        scanDestination: (MailMessageSnapshot, MailDestination) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        let snapshots = context.snapshots
        if let expectations, expectations.count != snapshots.count {
            throw MailError.invalidArgument(
                "expect has \(expectations.count) entries for \(snapshots.count) ids. Give one per id, in the same order, or leave expect out. Nothing was changed."
            )
        }

        // account is a check, never a redirect, as the engine's writes.py keeps it.
        if let accountToken, !accountToken.isEmpty {
            let resolution = try MailSearchScope.resolve(
                account: accountToken,
                mailbox: nil,
                mailboxes: context.mailboxes.map { $0.scopeRow() }
            )
            guard let wanted = resolution.accountID else {
                throw MailError.invalidArgument("unknown account: \(accountToken)")
            }
            for snapshot in snapshots {
                guard let actual = snapshot.accountID else {
                    throw MailWriteError.accountMismatch(
                        "The index names no account for \(snapshot.envelopeID), so it cannot be checked against \(accountToken). Nothing was changed."
                    )
                }
                guard actual.lowercased() == wanted.lowercased() else {
                    throw MailWriteError.accountMismatch(
                        "The message \(snapshot.envelopeID) is in another account, not \(accountToken). This tool does not move messages between accounts. Nothing was changed."
                    )
                }
            }
        }

        // Expectations against the fresh records, before Mail is asked anything.
        if let expectations {
            var rows: [String] = []
            var failed = false
            for (snapshot, expectation) in zip(snapshots, expectations) {
                if let detail = expectation.mismatch(snapshot: snapshot, mailboxes: context.mailboxes) {
                    failed = true
                    rows.append("\(snapshot.envelopeID): \(detail)")
                }
            }
            if failed {
                throw MailWriteError.expectationFailed(
                    "The message is not the one expected. \(rows.joined(separator: "; ")). Read the message again, then repeat the command with the record it is now. Nothing was changed."
                )
            }
        }

        // Destinations and the refusals that do not need Mail, all resolved first.
        var destinations: [MailDestination?] = Array(repeating: nil, count: snapshots.count)
        var warnings: [String] = []
        if action.isMove {
            let moveToken: String? =
                switch action {
                case .archive(let token): token
                case .move(let token): token
                case .setFlagged, .setRead: nil
                }
            let sharedDestination: MailDestination?
            if let moveToken {
                sharedDestination = try destination(token: moveToken, in: context)
            } else {
                sharedDestination = nil
            }
            for (index, snapshot) in snapshots.enumerated() {
                let destination =
                    try sharedDestination
                    ?? archiveDestination(for: snapshot, in: context)
                if MailMailboxPath.isSuperhuman(pathText: destination.pathText) {
                    throw MailWriteError.superhumanMailbox(
                        "\(destination.pathText) is a Superhuman mailbox. Superhuman keeps snoozed, muted and split state in those labels, and writing them from outside Superhuman leaves the two out of step. Move the message somewhere else, or do it in Superhuman. Nothing was changed."
                    )
                }
                if MailMailboxPath.isGmailPath(destination.pathParts) {
                    throw MailWriteError.gmailLabelStore(
                        "The destination \(destination.pathText) is inside Gmail's system mailboxes. Apple Mail's scripting interface can add a Gmail label to a message; it cannot take one away. Nothing was changed."
                    )
                }
                if MailMailboxPath.isGmailPath(snapshot.mailboxPathParts)
                    || MailMailboxPath.isGmailEmail(snapshot.accountEmail)
                {
                    throw MailWriteError.gmailLabelStore(
                        "The account \(snapshot.accountEmail ?? snapshot.accountID ?? "this message belongs to") keeps its mailboxes as Gmail labels. Apple Mail's scripting interface can add a Gmail label to a message. It cannot take one away. The message would arrive in \(destination.pathText) and stay in its present mailbox as well, in two places at once, so this tool does not do it. flag, unflag, mark-read and mark-unread work on this account. Nothing was changed."
                    )
                }
                if MailMailboxPath.isSuperhuman(pathText: snapshot.mailboxPathText) {
                    warnings.append(
                        "\(snapshot.messageID ?? snapshot.envelopeID) is in a Superhuman mailbox (\(snapshot.mailboxPathText)). Superhuman tracks this message; the change is still Mail's to make."
                    )
                }
                destinations[index] = destination
            }
        }

        // Mail's accounts, once: every later step names accounts as Mail does.
        let accountRows = try MailScriptAccount.list(
            from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
        )

        // Resolve every message in Mail before any change, as the engine resolves
        // every reference before its host event: one refusal changes nothing.
        var resolvedIDs: [Int64] = []
        var scriptAccounts: [MailScriptAccount] = []
        var destinationAccounts: [MailScriptAccount?] = []
        for (index, snapshot) in snapshots.enumerated() {
            let scriptAccount = try MailScriptAccounts.match(
                indexAccountID: snapshot.accountID,
                email: snapshot.accountEmail,
                in: accountRows
            )
            scriptAccounts.append(scriptAccount)
            if let destination = destinations[index] {
                destinationAccounts.append(
                    try MailScriptAccounts.match(
                        indexAccountID: destination.accountID,
                        email: destination.accountEmail,
                        in: accountRows
                    )
                )
            } else {
                destinationAccounts.append(nil)
            }
            resolvedIDs.append(
                try await resolveInMail(runner: runner, snapshot: snapshot, accountName: scriptAccount.name)
            )
        }

        // Change, then read back, one message at a time.
        var results: [Value] = []
        for (index, snapshot) in snapshots.enumerated() {
            let destination = destinations[index]
            var row: [String: Value] = [
                "id": .string(snapshot.envelopeID),
                "rowID": .int(Int(snapshot.rowID)),
                "messageId": snapshot.messageID.map(Value.string) ?? .null,
                "subject": .string(snapshot.subjectText),
                "account": .string(scriptAccounts[index].name),
                "foundIn": .string(snapshot.mailboxPathText),
                "destination": destination.map { Value.string($0.pathText) } ?? .null,
            ]
            do {
                let fields = try await runner.run(
                    MailScript.source,
                    calling: MailScript.apply(
                        account: scriptAccounts[index].name,
                        path: snapshot.mailboxPathText,
                        id: resolvedIDs[index],
                        action: action.scriptAction,
                        destinationAccount: destinationAccounts[index]?.name ?? "",
                        destinationPath: destination?.pathText ?? "",
                        snapshot: snapshot
                    )
                )
                guard fields.count == 7 else {
                    throw MailWriteError.scriptFailed("Mail returned an unexpected change answer")
                }
                switch fields[0] {
                case "ok":
                    row["changed"] = .bool(true)
                    row["code"] = .null
                    row["message"] = .null
                    var verified = false
                    switch action {
                    case .setFlagged(let flag):
                        verified = (fields[5] == "true") == flag
                        row["verified"] = .bool(verified)
                        row["flagged"] = .bool(fields[5] == "true")
                    case .setRead(let read):
                        verified = (fields[4] == "true") == read
                        if let reread = await rereadIsRead(snapshot) {
                            row["envelopeIsRead"] = .bool(reread)
                            if reread != read {
                                verified = false
                            }
                        }
                        row["verified"] = .bool(verified)
                    case .archive, .move:
                        let leafMatches = fields[6].lowercased() == (destination?.leaf.lowercased() ?? "")
                        verified = leafMatches
                        row["leftMailbox"] = .bool(leafMatches)
                        if let destination, let newID = await scanDestination(snapshot, destination) {
                            row["newId"] = .string(newID)
                            verified = true
                        }
                        row["verified"] = .bool(verified)
                    }
                case "mismatch":
                    row["changed"] = .bool(false)
                    row["verified"] = .bool(false)
                    row["code"] = .string("expectation_failed")
                    row["message"] = .string(
                        "Mail's message \(resolvedIDs[index]) no longer matches the index record (\"\(fields[2])\" from \(fields[3])). Nothing was changed for it."
                    )
                case "notfound":
                    row["changed"] = .bool(false)
                    row["verified"] = .bool(false)
                    row["code"] = .string("message_not_found")
                    row["message"] = .string(
                        "Mail has no message \(resolvedIDs[index]) in \(snapshot.mailboxPathText) any more. Nothing was changed for it."
                    )
                default:
                    row["changed"] = .null
                    row["verified"] = .null
                    row["code"] = .string("outcome_unknown")
                    row["message"] = .string(
                        "Mail answered the change with an unexpected reply, so whether it changed cannot be told. Look at the message in Mail before trying again."
                    )
                }
            } catch let error as MailWriteError where error.isProvablyNothing {
                row["changed"] = .bool(false)
                row["verified"] = .bool(false)
                row["code"] = .string("mail_refused")
                row["message"] = .string(error.localizedDescription)
            } catch {
                row["changed"] = .null
                row["verified"] = .null
                row["code"] = .string("outcome_unknown")
                row["cause"] = .string(String(describing: error))
                row["message"] = .string(
                    "The change was sent to Mail and no answer says what came of it (\(error.localizedDescription)). Look at the message in Mail before trying again; repeat the command only for messages that did not change. A moved message has a new id."
                )
            }
            results.append(.object(row))
        }

        // The engine's tally: settled means changed (or already there); a change
        // Mail took but reading back did not confirm makes the status partial.
        let changedCount = results.filter {
            $0.objectValue?["changed"] == .bool(true)
        }.count
        let unknownCount = results.filter {
            guard let changed = $0.objectValue?["changed"] else { return false }
            return changed.isNull
        }.count
        let settled = results.filter {
            $0.objectValue?["changed"] == .bool(true) || $0.objectValue?["code"] == .string("already_there")
        }.count
        var status = settled == results.count ? "ok" : settled == 0 ? "error" : "partial"
        if status == "ok",
            results.contains(where: {
                $0.objectValue?["changed"] == .bool(true) && $0.objectValue?["verified"] == .bool(false)
            })
        {
            status = "partial"
        }
        var payload: [String: Value] = [
            "status": .string(status),
            "verb": .string(action.verb),
            "count": .int(results.count),
            "changed": .int(changedCount),
            "unknown": .int(unknownCount),
            "results": .array(results),
        ]
        if !warnings.isEmpty {
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        return .object(payload)
    }

    /// The mailbox a token names, resolving to exactly one index mailbox.
    static func destination(token: String, in context: MailWriteContext) throws -> MailDestination {
        let resolution = try MailSearchScope.resolve(
            account: nil,
            mailbox: token,
            mailboxes: context.mailboxes.map { $0.scopeRow() }
        )
        guard let ids = resolution.mailboxRowIDs, ids.count == 1, let rowID = ids.first,
            let row = context.mailboxes.first(where: { $0.rowID == rowID })
        else {
            throw MailWriteError.mailboxUnknown(
                "The mailbox \(token) does not resolve to exactly one mailbox, so there is no precise destination. Nothing was changed."
            )
        }
        return MailDestination(row: row, versionURL: context.versionURL)
    }

    /// The account's archive mailbox by its guessed role, as the native side can
    /// know it. The engine reads the account's special-mailbox record instead;
    /// Envelope does not expose that, so a custom-named archive mailbox or an
    /// account with two archive-guessed mailboxes refuses here and can be named
    /// with the mailbox argument.
    static func archiveDestination(for snapshot: MailMessageSnapshot, in context: MailWriteContext) throws
        -> MailDestination
    {
        let candidates = context.mailboxes.filter { row in
            guard row.role == .archive else { return false }
            if let actual = snapshot.accountID, let theirs = row.accountID {
                return actual.lowercased() == theirs.lowercased()
            }
            if let actual = snapshot.accountEmail, let theirs = row.accountEmail {
                return actual.lowercased() == theirs.lowercased()
            }
            return false
        }
        guard candidates.count == 1, let only = candidates.first else {
            throw MailWriteError.mailboxUnknown(
                "iMCP+ does not know which mailbox archives mail for the account \(snapshot.accountEmail ?? snapshot.accountID ?? "this message belongs to") (the Envelope index does not record an account's archive mailbox). Name one with the mailbox argument. Nothing was changed."
            )
        }
        return MailDestination(row: only, versionURL: context.versionURL)
    }

    /// Resolves one record to one Mail message id, fetching candidates and then
    /// Message-ID headers only where the resolution tiers need them.
    static func resolveInMail(
        runner: any MailScriptRunning,
        snapshot: MailMessageSnapshot,
        accountName: String
    ) async throws -> Int64 {
        let byIDFields = try await runner.run(
            MailScript.source,
            calling: MailScript.messageRows(
                account: accountName,
                path: snapshot.mailboxPathText,
                mode: "id",
                arg1: String(snapshot.rowID),
                arg2: ""
            )
        )
        let byID = try MailCandidate.list(from: byIDFields)
        let idHits = byID.filter { $0.mailID == snapshot.rowID }
        var headers: [Int64: String] = [:]
        if let hit = idHits.first, hit.matches(snapshot), MailMessageID.looksLikeHeader(snapshot.messageID ?? "") {
            headers[hit.mailID] = try await headerID(
                runner: runner,
                snapshot: snapshot,
                accountName: accountName,
                mailID: hit.mailID
            )
        }
        var triple: [MailCandidate] = []
        let needsFallback = !(idHits.count == 1 && idHits[0].matches(snapshot))
        if needsFallback {
            let fields = try await runner.run(
                MailScript.source,
                calling: MailScript.messageRows(
                    account: accountName,
                    path: snapshot.mailboxPathText,
                    mode: "subjectSender",
                    arg1: snapshot.subjectText,
                    arg2: MailAddressing.extract(snapshot.sender ?? "")
                )
            )
            triple = try MailCandidate.list(from: fields).filter { $0.matches(snapshot) }
            if triple.count <= 10 {
                for candidate in triple {
                    headers[candidate.mailID] = try await headerID(
                        runner: runner,
                        snapshot: snapshot,
                        accountName: accountName,
                        mailID: candidate.mailID
                    )
                }
            }
        }
        switch MailResolver.resolve(snapshot: snapshot, byID: byID, byTriple: triple, headers: headers) {
        case .resolved(let mailID, _):
            return mailID
        case .ambiguous(let detail):
            throw MailWriteError.referenceAmbiguous(detail)
        case .notFound(let detail):
            throw MailWriteError.messageNotFound(detail)
        case .mismatch(let detail):
            throw MailWriteError.expectationFailed(detail)
        }
    }

    /// The Message-ID header Mail carries for one message, or "" when it has none.
    static func headerID(
        runner: any MailScriptRunning,
        snapshot: MailMessageSnapshot,
        accountName: String,
        mailID: Int64
    ) async throws -> String {
        let fields = try await runner.run(
            MailScript.source,
            calling: MailScript.messageSource(account: accountName, path: snapshot.mailboxPathText, id: mailID)
        )
        guard let source = fields.first else { return "" }
        return MailMessageID.headerValue(in: source, name: "Message-ID") ?? ""
    }
}

/// One inline attachment exactly as a caller sent it.
struct MailAttachmentSpec: Equatable {
    let name: String
    let data: Data

    /// Parses one `{name, content_base64}` item (the remote contract's shape;
    /// `contentBase64` is accepted as a spelling). A `path` item is refused:
    /// a sandboxed caller cannot hand Mail a file by a path it may not read,
    /// and a remote caller must not name files on this Mac.
    static func parse(_ value: Value, index: Int) throws -> MailAttachmentSpec {
        guard let object = value.objectValue else {
            throw MailError.invalidArgument("attachments[\(index)] must be an object with name and content_base64")
        }
        if object["path"] != nil {
            throw MailError.invalidArgument(
                "attachments[\(index)] names a path. Attach inline instead: {\"name\": \"file.pdf\", \"content_base64\": \"...\"}. Nothing was changed."
            )
        }
        guard let name = object["name"]?.stringValue, !name.isEmpty else {
            throw MailError.invalidArgument("attachments[\(index)] needs a name for its bytes")
        }
        guard let encoded = (object["content_base64"] ?? object["contentBase64"])?.stringValue else {
            throw MailError.invalidArgument("attachments[\(index)] needs content_base64 with its bytes")
        }
        guard let data = Data(base64Encoded: encoded, options: []) else {
            throw MailError.invalidArgument("attachments[\(index)].content_base64 is not base64")
        }
        guard !data.isEmpty else {
            throw MailError.invalidArgument("attachments[\(index)] is empty")
        }
        return MailAttachmentSpec(name: name, data: data)
    }
}

/// One attachment after decoding: safe name, size, and digest, with its bytes.
struct MailDecodedAttachment: Equatable {
    let name: String
    let data: Data
    let sha256: String

    var bytes: Int { data.count }

    var reportValue: Value {
        ["name": .string(name), "bytes": .int(bytes), "sha256": .string(sha256)]
    }
}

/// The fields a draft tool accepts, before templates and validation.
struct MailDraftFields {
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String? = nil
    var body: String? = nil
    var account: String? = nil
    var template: MailTemplate? = nil
    var templateName: String? = nil
    var variables: [String: String] = [:]
    var requestID: String? = nil
}

/// A draft after template application and validation, ready to stage and save.
struct MailBuiltDraft: Equatable {
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String
    let accountToken: String?
    let templateInfoName: String?
    let templateVariables: [String]
}

/// Draft building and attachment decoding.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): the address checks
/// and limits (`_addresses`, engine/drafts.py), the attachment name cleaning
/// and size limits (`_safe_name`, `MAX_ATTACHMENTS`, `MAX_FILE_BYTES`,
/// `MAX_TOTAL_BYTES`), and the template merge (engine/templates.py
/// `apply_template`).
enum MailDraftBuilder {
    static let maximumAttachments = 20
    static let maximumFileBytes = 15 * 1024 * 1024
    static let maximumTotalBytes = 18 * 1024 * 1024
    static let maximumSubjectCharacters = 2048
    static let maximumBodyCharacters = 100_000

    static func build(_ input: MailDraftFields) throws -> MailBuiltDraft {
        var to = input.to
        var cc = input.cc
        var bcc = input.bcc
        var subject = input.subject
        var body = input.body
        var account = input.account
        var templateName: String?
        var templateVariables: [String] = []

        if let template = input.template {
            if subject == nil || subject?.isEmpty == true {
                subject = template.subject
            }
            if body == nil || body?.isEmpty == true {
                body = template.body
            }
            if account == nil || account?.isEmpty == true {
                account = template.account.isEmpty ? nil : template.account
            }
            if to.isEmpty {
                to = template.to
            }
            if cc.isEmpty {
                cc = template.cc
            }
            if bcc.isEmpty {
                bcc = template.bcc
            }
            let merged = MailTemplate(
                subject: subject ?? "",
                body: body ?? "",
                to: to,
                cc: cc,
                bcc: bcc,
                account: account ?? "",
                updatedAt: template.updatedAt
            )
            let rendered = MailTemplates.render(merged, variables: input.variables)
            guard rendered.missing.isEmpty else {
                throw MailError.invalidArgument(
                    "The template \(input.templateName ?? "unnamed") needs a value for \(rendered.missing.joined(separator: ", ")). Pass them in variables. Nothing was changed."
                )
            }
            subject = rendered.fields.subject
            body = rendered.fields.body
            to = rendered.fields.to
            cc = rendered.fields.cc
            bcc = rendered.fields.bcc
            account = rendered.fields.account
            templateName = input.templateName
            templateVariables = input.variables.keys.sorted()
        } else if !input.variables.isEmpty {
            throw MailError.invalidArgument("variables fills a template; name one with template")
        }

        let subjectText = subject ?? ""
        let bodyText = body ?? ""
        guard subjectText.count <= maximumSubjectCharacters else {
            throw MailError.invalidArgument("subject is longer than \(maximumSubjectCharacters) characters")
        }
        guard bodyText.count <= maximumBodyCharacters else {
            throw MailError.invalidArgument("body is longer than \(maximumBodyCharacters) characters")
        }
        return MailBuiltDraft(
            to: try MailAddressing.validated(to, field: "to"),
            cc: try MailAddressing.validated(cc, field: "cc"),
            bcc: try MailAddressing.validated(bcc, field: "bcc"),
            subject: subjectText,
            body: bodyText,
            accountToken: (account?.isEmpty ?? true) ? nil : account,
            templateInfoName: templateName,
            templateVariables: templateVariables
        )
    }

    /// The engine's `_safe_name`: printable characters except `/\:` kept,
    /// trimmed, leading dots removed, at most 200 characters.
    static func safeName(_ name: String) -> String {
        var cleaned = ""
        for character in name where character.isPrintedForAttachment && !"/\\:".contains(character) {
            cleaned.append(character)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        guard !cleaned.isEmpty else { return "attachment" }
        return String(cleaned.prefix(200))
    }

    /// Decodes and checks inline attachments: count, per-file and total size,
    /// safe unique names, and a SHA-256 per file for reports and dedupe.
    static func decode(_ specs: [MailAttachmentSpec]) throws -> [MailDecodedAttachment] {
        guard specs.count <= maximumAttachments else {
            throw MailError.invalidArgument("A draft takes at most \(maximumAttachments) attachments")
        }
        var total = 0
        var used: Set<String> = []
        return try specs.map { spec in
            guard spec.data.count <= maximumFileBytes else {
                throw MailError.invalidArgument(
                    "\(spec.name) is \(spec.data.count) bytes; a draft attachment can be at most \(maximumFileBytes)."
                )
            }
            total += spec.data.count
            let safe = safeName(spec.name)
            var candidate = safe
            var suffix = 2
            while used.contains(candidate.lowercased()) {
                let stem = (safe as NSString).deletingPathExtension
                let ext = (safe as NSString).pathExtension
                candidate = ext.isEmpty || stem.isEmpty ? "\(safe)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                suffix += 1
            }
            used.insert(candidate.lowercased())
            return MailDecodedAttachment(name: candidate, data: spec.data, sha256: MailDigest.sha256Hex(spec.data))
        }
        .onTotalExceeding(total, limit: maximumTotalBytes)
    }
}

extension Character {
    /// Printable for a file name: not a control character.
    fileprivate var isPrintedForAttachment: Bool {
        !unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) }
    }
}

extension Array where Element == MailDecodedAttachment {
    fileprivate func onTotalExceeding(_ total: Int, limit: Int) throws -> [MailDecodedAttachment] {
        guard total <= limit else {
            throw MailError.invalidArgument(
                "The attachments come to \(total) bytes; a draft can carry at most \(limit)."
            )
        }
        return self
    }
}

/// SHA-256 hex, for attachment digests and request fingerprints.
enum MailDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }
}

/// One draft template, as stored: reusable subject, body, and recipients with
/// `{{placeholders}}` in any field.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): the name rule, the
/// field set, the placeholder syntax, and the body cap (engine/templates.py).
struct MailTemplate: Equatable, Codable {
    var subject: String
    var body: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var account: String
    var updatedAt: String?

    var fields: MailTemplateFields {
        MailTemplateFields(
            subject: subject.isEmpty ? nil : subject,
            body: body.isEmpty ? nil : body,
            to: to,
            cc: cc,
            bcc: bcc,
            account: account.isEmpty ? nil : account
        )
    }

    func value(name: String) -> Value {
        [
            "name": .string(name),
            "subject": .string(subject),
            "body": .string(body),
            "to": .array(to.map(Value.string)),
            "cc": .array(cc.map(Value.string)),
            "bcc": .array(bcc.map(Value.string)),
            "account": .string(account),
            "placeholders": .array(MailTemplates.placeholders(in: self).map(Value.string)),
            "updatedAt": updatedAt.map(Value.string) ?? .null,
        ]
    }
}

/// Template fields as a caller gives them (save) or as rendering returns them.
struct MailTemplateFields: Equatable {
    var subject: String? = nil
    var body: String? = nil
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var account: String? = nil

    var value: Value {
        [
            "subject": .string(subject ?? ""),
            "body": .string(body ?? ""),
            "to": .array(to.map(Value.string)),
            "cc": .array(cc.map(Value.string)),
            "bcc": .array(bcc.map(Value.string)),
            "account": .string(account ?? ""),
        ]
    }
}

/// Pure template logic: names, placeholders, rendering. Ported from MailCTL
/// by Federico Viticci (MIT licensed) (engine/templates.py).
enum MailTemplates {
    static let maximumBodyCharacters = 100_000

    static func isValidName(_ name: String) -> Bool {
        guard (1 ... 64).contains(name.count) else { return false }
        func isAlnum(_ character: Character) -> Bool {
            guard let value = character.asciiValue else { return false }
            return (48 ... 57).contains(value) || (65 ... 90).contains(value) || (97 ... 122).contains(value)
        }
        guard let first = name.first, isAlnum(first) else { return false }
        return name.dropFirst().allSatisfy { isAlnum($0) || " .-_".contains($0) }
    }

    private static let placeholderRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*\\}\\}"
    )

    static func placeholders(in template: MailTemplate) -> [String] {
        var found: [String] = []
        let texts =
            [template.subject, template.body, template.account]
            + template.to + template.cc + template.bcc
        for text in texts {
            for name in placeholderNames(in: text) where !found.contains(name) {
                found.append(name)
            }
        }
        return found
    }

    static func placeholderNames(in text: String) -> [String] {
        guard let placeholderRegex else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return placeholderRegex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[range])
        }
    }

    /// Fills every placeholder. Returns the filled fields, the missing names
    /// (in order), and the unused variable names (sorted).
    static func render(
        _ template: MailTemplate,
        variables: [String: String]
    ) -> (fields: MailTemplateFields, missing: [String], unused: [String]) {
        var missing: [String] = []
        var used: Set<String> = []

        func fill(_ text: String) -> String {
            guard let placeholderRegex else { return text }
            var result = ""
            var cursor = text.startIndex
            let fullRange = NSRange(text.startIndex..., in: text)
            for match in placeholderRegex.matches(in: text, range: fullRange) {
                guard let matched = Range(match.range, in: text),
                    let nameRange = Range(match.range(at: 1), in: text)
                else { continue }
                result += text[cursor ..< matched.lowerBound]
                let name = String(text[nameRange])
                if let value = variables[name] {
                    used.insert(name)
                    result += value
                } else {
                    if !missing.contains(name) {
                        missing.append(name)
                    }
                    result += text[matched]
                }
                cursor = matched.upperBound
            }
            result += text[cursor...]
            return result
        }

        let fields = MailTemplateFields(
            subject: fill(template.subject),
            body: fill(template.body),
            to: template.to.map(fill),
            cc: template.cc.map(fill),
            bcc: template.bcc.map(fill),
            account: fill(template.account)
        )
        return (fields, missing, variables.keys.filter { !used.contains($0) }.sorted())
    }
}

/// iMCP's own template store: one JSON file per template under Application
/// Support, 0700 folder and 0600 files, written atomically. Not shared with
/// the engine's templates (a different app's container); see the tool notes.
final class MailTemplateStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()

    init(directory: URL = MailWritePaths.templatesDirectory) {
        self.directory = directory
    }

    private func fileURL(for name: String) -> URL {
        directory.appendingPathComponent("\(name).json")
    }

    private func requireValidName(_ name: String) throws {
        guard MailTemplates.isValidName(name) else {
            throw MailError.invalidArgument(
                "\(name) is not a template name. Use up to 64 letters, digits, spaces, and . _ -, starting with a letter or digit."
            )
        }
    }

    func load(_ name: String) throws -> MailTemplate {
        try requireValidName(name)
        let url = fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MailWriteError.templateNotFound("There is no template called \(name).")
        }
        guard let data = try? Data(contentsOf: url),
            let template = try? JSONDecoder().decode(MailTemplate.self, from: data)
        else {
            throw MailWriteError.templateUnreadable("The template \(name) cannot be read.")
        }
        return template
    }

    /// Every readable template's summary, by name. Unreadable files are skipped,
    /// as the engine's list skips them.
    func list() -> [Value] {
        lock.lock()
        defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names.sorted()
            .filter { $0.hasSuffix(".json") }
            .compactMap { filename -> Value? in
                let name = String(filename.dropLast(5))
                guard MailTemplates.isValidName(name),
                    let data = try? Data(contentsOf: directory.appendingPathComponent(filename)),
                    let template = try? JSONDecoder().decode(MailTemplate.self, from: data)
                else { return nil }
                return [
                    "name": .string(name),
                    "subject": .string(template.subject),
                    "to": .array(template.to.map(Value.string)),
                    "account": .string(template.account),
                    "placeholders": .array(MailTemplates.placeholders(in: template).map(Value.string)),
                    "updatedAt": template.updatedAt.map(Value.string) ?? .null,
                ]
            }
    }

    /// Saves a template. A name that already exists refuses unless `replace`.
    @discardableResult
    func save(name: String, fields: MailTemplateFields, replace: Bool) throws -> MailTemplate {
        try requireValidName(name)
        let body = fields.body ?? ""
        guard body.count <= MailTemplates.maximumBodyCharacters else {
            throw MailError.invalidArgument(
                "A template body can be at most \(MailTemplates.maximumBodyCharacters) characters."
            )
        }
        let template = MailTemplate(
            subject: fields.subject ?? "",
            body: body,
            to: fields.to,
            cc: fields.cc,
            bcc: fields.bcc,
            account: fields.account ?? "",
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: name)
        if FileManager.default.fileExists(atPath: url.path), !replace {
            throw MailWriteError.templateExists(
                "There is already a template called \(name). Pass replace true to overwrite it."
            )
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(template)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return template
    }
}

/// Draft request ids: at-most-once records under Application Support.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed) from the engine's
/// simplified contract (engine/drafts.py `begin_request`/`finish_request`):
/// a claim is written before Mail is asked; a finished claim replays its
/// recorded result; a pending claim refuses as uncertain (its draft may
/// exist); a claim reused for a different draft refuses. The fingerprint
/// covers the verb, the built draft, the attachment digests, and the source
/// message key, so the same id on another message is a different draft.
/// Records expire after seven days.
final class MailDraftRequestStore: @unchecked Sendable {
    static let ttlSeconds: TimeInterval = 7 * 24 * 60 * 60

    struct Record: Codable {
        var state: String
        var fingerprint: String
        var sourceKey: String?
        var payload: Value?
        var startedAt: TimeInterval
    }

    enum BeginOutcome {
        case proceed
        case replay(Value)
    }

    let directory: URL
    private let lock = NSLock()

    init(directory: URL = MailWritePaths.draftRequestsDirectory) {
        self.directory = directory
    }

    static func isValidRequestID(_ requestID: String) -> Bool {
        guard (1 ... 128).contains(requestID.count) else { return false }
        return requestID.allSatisfy { character in
            guard let value = character.asciiValue else { return false }
            return (48 ... 57).contains(value) || (65 ... 90).contains(value) || (97 ... 122).contains(value)
                || "._:-".contains(character)
        }
    }

    private func fileURL(for requestID: String) -> URL {
        directory.appendingPathComponent("\(MailDigest.sha256Hex(requestID)).json")
    }

    /// What makes two calls the same call: the content and the message answered.
    static func fingerprint(
        verb: String,
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        account: String?,
        attachmentSHA256s: [String],
        sourceKey: String?
    ) -> String {
        let shape: [String: Any] = [
            "verb": verb,
            "to": to,
            "cc": cc,
            "bcc": bcc,
            "subject": subject,
            "body": body,
            "account": account ?? "",
            "files": attachmentSHA256s,
            "source": sourceKey ?? "",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: shape, options: [.sortedKeys]) else {
            return "v1:" + MailDigest.sha256Hex(verb + subject + body)
        }
        return "v1:" + MailDigest.sha256Hex(data)
    }

    private func purgeStale(now: TimeInterval) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date,
                now - modified.timeIntervalSince1970 > Self.ttlSeconds
            {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Claims `requestID`, or returns what an earlier call with it already did.
    func begin(requestID: String, fingerprint: String, sourceKey: String?) throws -> BeginOutcome {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        purgeStale(now: now)
        let url = fileURL(for: requestID)
        if FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                let earlier = try? JSONDecoder().decode(Record.self, from: data)
            else {
                throw MailWriteError.draftStateUncertain(
                    "An earlier call with request id \(requestID) started and did not say how it ended, so its draft may already be in Drafts. Look there before making it again, and use a new request id if it is not."
                )
            }
            let pendingDetail =
                earlier.state != "done"
                ? " That call never said how it ended, so its draft may already be in Drafts. Look there before trying again."
                : " Use a new one."
            if earlier.sourceKey != nil, sourceKey != nil, earlier.sourceKey != sourceKey {
                throw MailWriteError.requestIDReused(
                    "The request id \(requestID) was already used for a draft on a different message.\(pendingDetail)"
                )
            }
            guard earlier.fingerprint == fingerprint else {
                throw MailWriteError.requestIDReused(
                    "The request id \(requestID) was already used for a different draft.\(pendingDetail)"
                )
            }
            if earlier.state == "done", let payload = earlier.payload {
                return .replay(payload)
            }
            throw MailWriteError.draftStateUncertain(
                "An earlier call with request id \(requestID) started and did not say how it ended, so its draft may already be in Drafts. Look there before making it again, and use a new request id if it is not."
            )
        }
        let record = Record(
            state: "pending",
            fingerprint: fingerprint,
            sourceKey: sourceKey,
            payload: nil,
            startedAt: now
        )
        try write(record, to: url)
        return .proceed
    }

    /// Records a finished call's result for replay.
    func finish(requestID: String, payload: Value) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: requestID)
        var record: Record =
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
            ?? Record(
                state: "pending",
                fingerprint: "",
                sourceKey: nil,
                payload: nil,
                startedAt: Date().timeIntervalSince1970
            )
        record.state = "done"
        record.payload = payload
        try write(record, to: url)
    }

    /// Forgets a claim whose call provably made nothing, so the id can be used again.
    func release(requestID: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL(for: requestID))
    }

    private func write(_ record: Record, to url: URL) throws {
        let data = try JSONEncoder().encode(record)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// The source message of a reply or forward, as the index reads it.
struct MailSourceContent {
    let headers: [(name: String, value: String)]
    let body: String
    let attachmentNames: [String]

    init(headers: [(name: String, value: String)], body: String, attachmentNames: [String]) {
        self.headers = headers
        self.body = body
        self.attachmentNames = attachmentNames
    }

    init(content: Envelope.Content) {
        self.init(
            headers: content.headers.map { (name: $0.name, value: $0.value) },
            body: content.body,
            attachmentNames: content.attachments.enumerated().map { index, attachment in
                attachment.filename ?? "attachment \(index + 1)"
            }
        )
    }

    func value(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }
}

/// Reply and forward text composition.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): `compose_text`,
/// `_when`, and `delivered_to` (engine/drafts.py). Mail writes a quoted
/// original only into a compose window, and these tools never open one, so
/// the quote is made here in plain text; threading headers are Mail's own,
/// set by its reply verb, never composed here.
enum MailComposeText {
    static let quoteMaximumCharacters = 100_000

    static func compose(
        verb: String,
        body: String?,
        source: MailSourceContent,
        original: String?
    ) -> String {
        var parts: [String] = []
        if let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
        }
        if let original {
            let text =
                original
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if verb == "reply-draft" {
                let sender = source.value("From") ?? "the sender"
                let quoted = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.isEmpty ? ">" : "> \($0)" }
                    .joined(separator: "\n")
                parts.append("On \(when(source.value("Date"))), \(sender) wrote:\n\n\(quoted)\n")
            } else {
                var lines = ["Begin forwarded message:", ""]
                for name in ["From", "Subject", "Date", "To", "Cc", "Reply-To"] {
                    if let value = source.value(name) {
                        lines.append(
                            "\(name): \(value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))"
                        )
                    }
                }
                parts.append(lines.joined(separator: "\n") + "\n\n" + text + "\n")
            }
        }
        return parts.joined(separator: "\n")
    }

    /// The attribution date, as the engine's `_when` formats it; the raw
    /// header when it cannot be parsed.
    static func when(_ dateHeader: String?) -> String {
        guard let dateHeader else { return "" }
        let formatters = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss Z",
            "dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm:ss (Z)",
        ]
        for format in formatters {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = format
            if let date = parser.date(from: dateHeader) {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US")
                formatter.dateFormat = "MMM d, yyyy, 'at' HH:mm"
                return formatter.string(from: date)
            }
        }
        return dateHeader.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The addresses a message was delivered to, which are the reader's own:
    /// `Original-Recipient: rfc822;<address>`, `Delivered-To`, `X-Original-To`.
    static func deliveredTo(_ source: MailSourceContent) -> [String] {
        var found: [String] = []
        for name in ["Original-Recipient", "Delivered-To", "X-Original-To"] {
            guard let raw = source.value(name) else { continue }
            for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
                var candidate = String(line)
                if candidate.lowercased().hasPrefix("rfc822"), let semicolon = candidate.firstIndex(of: ";") {
                    candidate = String(candidate[candidate.index(after: semicolon)...])
                }
                for piece in candidate.split(separator: ",") {
                    let address = MailAddressing.extract(String(piece)).lowercased()
                    if address.contains("@"), !found.contains(address) {
                        found.append(address)
                    }
                }
            }
        }
        return found
    }
}

/// The three draft verbs: a new message, a reply, or a forward, saved in Mail
/// and never sent. Everything checkable is checked before Mail is asked
/// anything; attachments are staged under Application Support for Mail to
/// read; a `request_id` claim is taken before the saving script runs and
/// released only when the failure proves no draft was made.
enum MailDraftWrites {
    /// Staged copies outlive their call by this much when the outcome is
    /// unknown, as the engine keeps them (its one-hour staging TTL).
    static let stagingTTLSeconds: TimeInterval = 60 * 60

    /// The outcome of resolving a reply or forward source inside Mail.
    private struct ResolvedSource {
        let scriptAccount: MailScriptAccount
        let allAccounts: [MailScriptAccount]
        let mailID: Int64
    }

    // MARK: - draft-create

    static func create(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        fields: MailDraftFields,
        attachments: [MailAttachmentSpec],
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        let built = try MailDraftBuilder.build(fields)
        let decoded = try MailDraftBuilder.decode(attachments)
        let startedAt = Date()

        var sender = ""
        if let token = built.accountToken {
            let rows = try MailScriptAccount.list(
                from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
            )
            let account = try MailScriptAccounts.matchToken(token, in: rows)
            guard let address = account.addresses.first else {
                throw MailWriteError.accountHasNoAddress(
                    "The account \(account.name) has no address to write from."
                )
            }
            sender = address
        }

        let stage = try stage(decoded, in: stagingDirectory)
        purgeStaleStaging(stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "draft-create",
            to: built.to,
            cc: built.cc,
            bcc: built.bcc,
            subject: built.subject,
            body: built.body,
            account: built.accountToken,
            attachmentSHA256s: decoded.map(\.sha256),
            sourceKey: nil
        )
        if let requestID = fields.requestID {
            if case .replay(let payload) = try requestStore.begin(
                requestID: requestID,
                fingerprint: fingerprint,
                sourceKey: nil
            ) {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.makeDraft(
                    subject: built.subject,
                    content: built.body,
                    sender: sender,
                    to: built.to,
                    cc: built.cc,
                    bcc: built.bcc,
                    attachments: stage.paths
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID = fields.requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID = fields.requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        var warnings: [String] = []
        let verified =
            readBack.subject == built.subject
            && MailOutgoingReadBack.contentMatches(readBack.content, expected: built.body)
            && MailOutgoingReadBack.recipientsMatch(readBack.to, expected: built.to)
            && MailOutgoingReadBack.recipientsMatch(readBack.cc, expected: built.cc)
            && MailOutgoingReadBack.recipientsMatch(readBack.bcc, expected: built.bcc)
            && decoded.allSatisfy { item in
                readBack.attachmentNames.contains(where: { $0.lowercased() == item.name.lowercased() })
            }
        if !verified {
            warnings.append(
                "The draft was saved, but reading it back did not confirm it (subject, content, recipients, or attachments differ). Look in Drafts before relying on it."
            )
        }
        var payload: [String: Value] = [
            "status": .string(verified ? "ok" : "partial"),
            "verb": .string("draft-create"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
                "account": .string(sender),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "attachments": .array(decoded.map(\.reportValue)),
        ]
        payload["draftId"] = await findDraftID(built.subject, startedAt).map(Value.string) ?? .null
        if let templateName = built.templateInfoName {
            payload["template"] = [
                "name": .string(templateName),
                "variables": .array(built.templateVariables.map(Value.string)),
            ]
        }
        if let requestID = fields.requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
            }
        }
        if !warnings.isEmpty {
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - reply-draft

    static func reply(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent,
        body: String?,
        replyAll: Bool,
        cc: [String],
        bcc: [String],
        attachments: [MailAttachmentSpec],
        accountToken: String?,
        requestID: String?,
        expectation: MailExpectation?,
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        try refuseDraftSource(snapshot)
        if let expectation,
            let detail = expectation.mismatch(snapshot: snapshot, mailboxes: context.mailboxes)
        {
            throw MailWriteError.expectationFailed(
                "The message is not the one expected (\(detail)). Read the message again, then repeat the command. Nothing was changed."
            )
        }
        let extraCC = try MailAddressing.validated(cc, field: "cc")
        let extraBCC = try MailAddressing.validated(bcc, field: "bcc")
        if let body, body.count > MailDraftBuilder.maximumBodyCharacters {
            throw MailError.invalidArgument(
                "body is longer than \(MailDraftBuilder.maximumBodyCharacters) characters"
            )
        }
        let decoded = try MailDraftBuilder.decode(attachments)
        let resolved = try await resolveSource(
            runner: runner,
            context: context,
            snapshot: snapshot,
            accountToken: accountToken
        )

        let cut = MailTextTruncation.truncated(source.body, maxChars: MailComposeText.quoteMaximumCharacters)
        let original: String? = cut.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cut.text
        var warnings: [String] = []
        if original == nil {
            warnings.append(
                "The original's text is empty in the local index, so the draft does not quote it."
            )
        } else if cut.truncated {
            warnings.append(
                "The original is longer than \(MailComposeText.quoteMaximumCharacters) characters; the draft carries the first \(MailComposeText.quoteMaximumCharacters)."
            )
        }
        let content = MailComposeText.compose(verb: "reply-draft", body: body, source: source, original: original)

        var own: Set<String> = []
        for account in resolved.allAccounts {
            own.formUnion(account.addresses.map { $0.lowercased() })
        }
        own.formUnion(MailComposeText.deliveredTo(source))

        let stage = try stage(decoded, in: stagingDirectory)
        purgeStaleStaging(stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "reply-draft",
            to: [],
            cc: extraCC,
            bcc: extraBCC,
            subject: "",
            body: content,
            account: accountToken,
            attachmentSHA256s: decoded.map(\.sha256),
            sourceKey: snapshot.sourceKey
        )
        if let requestID {
            if case .replay(let payload) = try requestStore.begin(
                requestID: requestID,
                fingerprint: fingerprint,
                sourceKey: snapshot.sourceKey
            ) {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let startedAt = Date()
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.reply(
                    account: resolved.scriptAccount.name,
                    path: snapshot.mailboxPathText,
                    id: resolved.mailID,
                    replyAll: replyAll,
                    exclude: replyAll ? own.sorted() : [],
                    content: content,
                    cc: extraCC,
                    bcc: extraBCC,
                    attachments: stage.paths
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        let contentVerified = MailOutgoingReadBack.contentMatches(readBack.content, expected: content)
        let threaded = threadedStatus(readBack: readBack, snapshot: snapshot, source: source)
        if threaded == false {
            warnings.append("The draft does not name the original in In-Reply-To, so it may not thread.")
        } else if threaded == nil {
            warnings.append(
                "The saved draft's source could not be read, so its threading headers (In-Reply-To, References) cannot be verified. It was made with Mail's own reply, which sets them."
            )
        }
        for address in (readBack.to + readBack.cc).map(MailAddressing.extract) where own.contains(address.lowercased())
        {
            warnings.append("Mail kept your own address \(address) in the reply.")
        }
        let verified = contentVerified
        if !verified {
            warnings.append(
                "The draft was saved, but reading its content back did not confirm it. Look in Drafts before relying on it."
            )
        }

        var payload: [String: Value] = [
            "status": .string("ok"),
            "verb": .string("reply-draft"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "threaded": threaded.map { Value.bool($0) } ?? .null,
            "source": sourceValue(snapshot: snapshot),
            "attachments": .array(decoded.map(\.reportValue)),
        ]
        payload["draftId"] = await findDraftID(readBack.subject, startedAt).map(Value.string) ?? .null
        if let requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
            } else if !warnings.isEmpty {
                payload["status"] = .string("partial")
            }
        } else if !warnings.isEmpty {
            payload["status"] = .string("partial")
        }
        if !warnings.isEmpty {
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - forward-draft

    static func forward(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent,
        to: [String],
        cc: [String],
        bcc: [String],
        body: String?,
        attachments: [MailAttachmentSpec],
        accountToken: String?,
        requestID: String?,
        expectation: MailExpectation?,
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        try refuseDraftSource(snapshot)
        if let expectation,
            let detail = expectation.mismatch(snapshot: snapshot, mailboxes: context.mailboxes)
        {
            throw MailWriteError.expectationFailed(
                "The message is not the one expected (\(detail)). Read the message again, then repeat the command. Nothing was changed."
            )
        }
        let recipients = try MailAddressing.validated(to, field: "to")
        guard !recipients.isEmpty else {
            throw MailError.invalidArgument("forward-draft needs at least one to address")
        }
        let extraCC = try MailAddressing.validated(cc, field: "cc")
        let extraBCC = try MailAddressing.validated(bcc, field: "bcc")
        if let body, body.count > MailDraftBuilder.maximumBodyCharacters {
            throw MailError.invalidArgument(
                "body is longer than \(MailDraftBuilder.maximumBodyCharacters) characters"
            )
        }
        let decoded = try MailDraftBuilder.decode(attachments)
        let resolved = try await resolveSource(
            runner: runner,
            context: context,
            snapshot: snapshot,
            accountToken: accountToken
        )

        let cut = MailTextTruncation.truncated(source.body, maxChars: MailComposeText.quoteMaximumCharacters)
        let original: String? = cut.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cut.text
        var warnings: [String] = []
        if original == nil {
            warnings.append(
                "The original's text is empty in the local index, so the draft does not repeat it; its attachments are still forwarded."
            )
        } else if cut.truncated {
            warnings.append(
                "The original is longer than \(MailComposeText.quoteMaximumCharacters) characters; the draft carries the first \(MailComposeText.quoteMaximumCharacters)."
            )
        }
        let content = MailComposeText.compose(verb: "forward-draft", body: body, source: source, original: original)
        let setContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let stage = try stage(decoded, in: stagingDirectory)
        purgeStaleStaging(stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "forward-draft",
            to: recipients,
            cc: extraCC,
            bcc: extraBCC,
            subject: "",
            body: content,
            account: accountToken,
            attachmentSHA256s: decoded.map(\.sha256),
            sourceKey: snapshot.sourceKey
        )
        if let requestID {
            if case .replay(let payload) = try requestStore.begin(
                requestID: requestID,
                fingerprint: fingerprint,
                sourceKey: snapshot.sourceKey
            ) {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let startedAt = Date()
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.forward(
                    account: resolved.scriptAccount.name,
                    path: snapshot.mailboxPathText,
                    id: resolved.mailID,
                    to: recipients,
                    cc: extraCC,
                    bcc: extraBCC,
                    attachments: stage.paths,
                    setContent: setContent,
                    content: content
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        // Per-file carry report for the original's attachments. Envelope holds
        // names only, no bytes, so when the text was set as a whole the originals
        // cannot be re-attached (Mail drops what its forward carried at that
        // moment, as the engine measured); when Mail's own forward text was kept,
        // the read-back names say what arrived.
        var attachmentRows: [Value] = []
        for name in source.attachmentNames {
            if setContent {
                attachmentRows.append([
                    "name": .string(name),
                    "carried": .bool(false),
                    "forwarded": .bool(true),
                    "reason": .string(
                        "Mail drops the attachments its forward carried when the forward's text is set, and the Envelope index holds no attachment bytes to re-attach it with."
                    ),
                ])
            } else if readBack.attachmentNames.contains(where: { $0.lowercased() == name.lowercased() }) {
                attachmentRows.append([
                    "name": .string(name),
                    "carried": .bool(true),
                    "forwarded": .bool(true),
                ])
            } else {
                attachmentRows.append([
                    "name": .string(name),
                    "carried": .bool(false),
                    "forwarded": .bool(true),
                    "reason": .string("Mail's forward did not carry this attachment into the draft."),
                ])
            }
        }
        for item in decoded {
            let carried = readBack.attachmentNames.contains(where: { $0.lowercased() == item.name.lowercased() })
            var row = item.reportValue.objectValue ?? [:]
            row["carried"] = .bool(carried)
            row["forwarded"] = .bool(false)
            if !carried {
                row["reason"] = .string("The saved draft does not name this attachment on read-back.")
                warnings.append("The attachment \(item.name) was not confirmed in the saved draft.")
            }
            attachmentRows.append(.object(row))
        }
        if setContent, !source.attachmentNames.isEmpty {
            warnings.append(
                "Mail has not carried these attachments of the original into the forward (the text was set): \(source.attachmentNames.joined(separator: ", "))."
            )
        }

        let verified =
            MailOutgoingReadBack.recipientsMatch(readBack.to, expected: recipients)
            && MailOutgoingReadBack.recipientsMatch(readBack.cc, expected: extraCC)
            && MailOutgoingReadBack.recipientsMatch(readBack.bcc, expected: extraBCC)
            && (!setContent || MailOutgoingReadBack.contentMatches(readBack.content, expected: content))
        if !verified {
            warnings.append(
                "The draft was saved, but reading it back did not confirm it. Look in Drafts before relying on it."
            )
        }

        var payload: [String: Value] = [
            "status": .string("ok"),
            "verb": .string("forward-draft"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "source": sourceValue(snapshot: snapshot),
            "attachments": .array(attachmentRows),
        ]
        payload["draftId"] = await findDraftID(readBack.subject, startedAt).map(Value.string) ?? .null
        if let requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
            } else if !warnings.isEmpty {
                payload["status"] = .string("partial")
            }
        } else if !warnings.isEmpty {
            payload["status"] = .string("partial")
        }
        if !warnings.isEmpty {
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - shared

    /// Refuses a draft or outbox source, as the engine refuses replying to a draft.
    static func refuseDraftSource(_ snapshot: MailMessageSnapshot) throws {
        guard snapshot.mailboxRole != .drafts, snapshot.mailboxRole != .outbox else {
            throw MailWriteError.sourceIsDraft(
                "The message \(snapshot.envelopeID) is a draft. Mail cannot reply to or forward a draft. Edit the draft in Mail instead. Nothing was changed."
            )
        }
    }

    /// Accounts, the source's scripting account, the account-token check, and
    /// the source's resolution inside Mail — all before any draft script runs.
    private static func resolveSource(
        runner: any MailScriptRunning,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        accountToken: String?
    ) async throws -> ResolvedSource {
        let rows = try MailScriptAccount.list(
            from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
        )
        let scriptAccount = try MailScriptAccounts.match(
            indexAccountID: snapshot.accountID,
            email: snapshot.accountEmail,
            in: rows
        )
        if let accountToken, !accountToken.isEmpty {
            let byScript = MailScriptAccounts.tokenMatches(accountToken, account: scriptAccount)
            var byIndex = false
            if let resolution = try? MailSearchScope.resolve(
                account: accountToken,
                mailbox: nil,
                mailboxes: context.mailboxes.map { $0.scopeRow() }
            ), let wanted = resolution.accountID, let actual = snapshot.accountID {
                byIndex = actual.lowercased() == wanted.lowercased()
            }
            guard byScript || byIndex else {
                throw MailWriteError.accountMismatch(
                    "The message \(snapshot.envelopeID) is in the account \(scriptAccount.name), not \(accountToken). Mail answers from the account that received the message. Nothing was changed."
                )
            }
        }
        let mailID = try await MailMessageWrites.resolveInMail(
            runner: runner,
            snapshot: snapshot,
            accountName: scriptAccount.name
        )
        return ResolvedSource(scriptAccount: scriptAccount, allAccounts: rows, mailID: mailID)
    }

    /// Whether the saved draft threads to the original, when both Message-IDs
    /// are known and the draft's source could be read. Nil is unknown, never guessed.
    static func threadedStatus(
        readBack: MailOutgoingReadBack,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent
    ) -> Bool? {
        guard let expected = snapshot.messageID, MailMessageID.looksLikeHeader(expected) else {
            return nil
        }
        let sourceText = readBack.source
        guard !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let normalizedExpected = MailMessageID.normalized(expected)
        for name in ["In-Reply-To", "References"] {
            if let value = MailMessageID.headerValue(in: sourceText, name: name) {
                if value.lowercased().contains(normalizedExpected) {
                    return true
                }
            }
        }
        // A readable source with neither header naming the original: not threaded.
        if MailMessageID.headerValue(in: sourceText, name: "In-Reply-To") != nil
            || MailMessageID.headerValue(in: sourceText, name: "References") != nil
        {
            return false
        }
        return nil
    }

    private static func sourceValue(snapshot: MailMessageSnapshot) -> Value {
        [
            "id": .string(snapshot.envelopeID),
            "messageId": snapshot.messageID.map(Value.string) ?? .null,
        ]
    }

    private static func checkedReadBack(_ fields: [String]) throws -> MailOutgoingReadBack {
        guard let status = fields.first else {
            throw MailWriteError.scriptFailed("Mail returned no draft answer")
        }
        if status == "notfound" {
            throw MailWriteError.messageNotFound(
                "Mail no longer has that message, so no draft was saved. Read it again before writing."
            )
        }
        guard status == "ok" else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected draft answer")
        }
        return try MailOutgoingReadBack.parse(fields: fields)
    }

    private static func errorAsMailWrite(_ error: Error) -> MailWriteError {
        (error as? MailWriteError) ?? .scriptFailed(String(describing: error))
    }

    private static func unknownDraftError(requestID: String, error: Error) -> Error {
        MailWriteError.outcomeUnknown(
            "The draft may exist. Look in Drafts before trying again. (\(error.localizedDescription)) The request id \(requestID) stays claimed, so a retry reports this draft as uncertain rather than making another."
        )
    }

    private static func replayed(_ payload: Value) -> Value {
        guard var object = payload.objectValue else { return payload }
        object["replayed"] = .bool(true)
        return .object(object)
    }

    /// Finishes a claim; on failure warns (the draft exists, the record does not).
    /// Returns false when the record could not be written.
    private static func finishClaim(
        requestStore: MailDraftRequestStore,
        requestID: String,
        payload: Value,
        warnings: inout [String]
    ) -> Bool {
        do {
            try requestStore.finish(requestID: requestID, payload: payload)
            return true
        } catch {
            warnings.append(
                "The draft was saved, and iMCP+ could not record the request id (\(error.localizedDescription)). A retry with the same id will report the draft as uncertain rather than make another."
            )
            return false
        }
    }

    /// Writes decoded attachments into a fresh staging folder (0700 folder,
    /// 0600 files) and returns the folder and the paths Mail attaches by.
    private static func stage(
        _ decoded: [MailDecodedAttachment],
        in root: URL
    ) throws -> (directory: URL, paths: [String]) {
        // The returned folder is always a fresh subfolder, so cleanup can never
        // remove the staging root (or another call's files) with it.
        guard !decoded.isEmpty else { return (root.appendingPathComponent(UUID().uuidString), []) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var paths: [String] = []
        for item in decoded {
            let url = directory.appendingPathComponent(item.name)
            try item.data.write(to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            paths.append(url.path)
        }
        return (directory, paths)
    }

    private static func cleanup(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func purgeStaleStaging(_ root: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        let cutoff = Date().timeIntervalSince1970 - stagingTTLSeconds
        for name in names {
            let url = root.appendingPathComponent(name)
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date,
                modified.timeIntervalSince1970 < cutoff
            {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// Creating a mailbox through Mail scripting.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): the path checks
/// and refusals of `_mailbox_request` (engine/writes.py) — levels separated
/// by `/`, printable, at most 255 characters, refused inside `[Gmail]` and
/// for Superhuman labels. A path that exists is reported and left alone.
enum MailMailboxWrites {
    static func validatedPath(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !trimmed.isEmpty,
            !parts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            trimmed.count <= 255,
            trimmed.allSatisfy({ !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } })
        else {
            throw MailError.invalidArgument(
                "\(name) is not a mailbox path. Separate levels with /, as in Receipts/2026."
            )
        }
        if MailMailboxPath.isSuperhuman(pathText: trimmed) {
            throw MailWriteError.superhumanMailbox(
                "\(trimmed) would be a Superhuman mailbox. Superhuman keeps its own state in those labels."
            )
        }
        if parts.first?.lowercased() == "[gmail]" {
            throw MailError.invalidArgument(
                "[Gmail] holds Gmail's own mailboxes. Make the mailbox somewhere else."
            )
        }
        return trimmed
    }

    static func create(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        name: String,
        account: String
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        let path = try validatedPath(name)
        let rows = try MailScriptAccount.list(
            from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
        )
        let scriptAccount = try MailScriptAccounts.matchToken(account, in: rows)
        let fields = try await runner.run(
            MailScript.source,
            calling: MailScript.createMailbox(account: scriptAccount.name, path: path)
        )
        guard fields.count == 2 else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected mailbox answer")
        }
        let leaf = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        let verified = fields[1].lowercased() == leaf.lowercased()
        return [
            "status": .string(verified ? "ok" : "partial"),
            "changed": .bool(fields[0] == "created"),
            "created": .bool(fields[0] == "created"),
            "exists": .bool(fields[0] == "exists"),
            "mailbox": .string(path),
            "account": .string(scriptAccount.name),
            "verified": .bool(verified),
        ]
    }
}

/// Turning a rule on or off by editing its entry in RulesActiveState.plist.
///
/// The Tier C read (`MailPlists.rules`) already decodes the active-state list;
/// this is the write half of the same file. The transform preserves the
/// stored shape exactly (the ubiquitous-dictionary wrapper, sibling keys,
/// wrapped or bare values) and the caller replaces the file atomically in its
/// own folder, then reads the state back.
///
/// Grant limit, precisely: the Mail folder bookmark iMCP stores is created
/// with `.securityScopeAllowOnlyReadAccess`, so the sandboxed app cannot write
/// this plist at all today, and Mail owns the file besides (it is a synced
/// ubiquitous dictionary Mail rewrites). `apply` therefore refuses unless the
/// file is writable under the current grant, with the reason named, instead
/// of attempting a half-write. With a read-write grant the same code path
/// writes, atomically, and verifies.
enum MailRuleToggle {
    /// A rule id `Value` as the active-state map keys it, as the engine's
    /// `keyString` keys it (engine/plists.py).
    static func keyString(_ value: Value?) -> String? {
        guard let value, !value.isNull else { return nil }
        if let string = value.stringValue {
            return string
        }
        if let number = value.intValue {
            return "\(number)"
        }
        if let flag = value.boolValue {
            return flag ? "1" : "0"
        }
        if let number = value.doubleValue {
            return number.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(number))" : "\(number)"
        }
        return nil
    }

    /// The active-state plist with one rule's entry set to `enabled`, stored
    /// form preserved: a ubiquitous `data` wrapper keeps each entry's siblings
    /// and only its `value` changes (or is added); a plain map keeps bare
    /// entries bare and wrapped entries wrapped.
    static func updatedActivePlist(_ plist: Any?, ruleID: String, enabled: Bool) throws -> Any {
        guard let dict = plist as? [String: Any] else {
            throw MailWriteError.rulePlistUnavailable(
                "RulesActiveState.plist does not hold a readable dictionary, so no rule's state can be set precisely. Nothing was changed."
            )
        }
        let flag = NSNumber(value: enabled)
        var root = dict
        if let data = dict["data"] as? [String: Any] {
            var updated = data
            var entry = updated[ruleID] as? [String: Any] ?? [:]
            entry["value"] = flag
            updated[ruleID] = entry
            root["data"] = updated
        } else if var entry = root[ruleID] as? [String: Any], entry["value"] != nil {
            entry["value"] = flag
            root[ruleID] = entry
        } else {
            root[ruleID] = flag
        }
        return root
    }

    /// Writes the updated active-state plist over `activeURL`, atomically.
    /// Refuses precisely before touching anything when the file is missing or
    /// not writable under the current grant.
    static func apply(
        activePlist: Any?,
        activeURL: URL,
        ruleID: String,
        enabled: Bool,
        isWritable: Bool
    ) throws {
        guard FileManager.default.fileExists(atPath: activeURL.path) else {
            throw MailWriteError.rulePlistUnavailable(
                "RulesActiveState.plist does not exist in the scoped Mail folder, so no rule's state can be set. Nothing was changed."
            )
        }
        guard isWritable else {
            throw MailWriteError.ruleGrantBlocked(
                "RulesActiveState.plist is not writable under the Mail folder grant iMCP holds: the stored bookmark is read-only, and Mail itself owns this file. Nothing was changed."
            )
        }
        let updated = try updatedActivePlist(activePlist, ruleID: ruleID, enabled: enabled)
        let existing = (try? Data(contentsOf: activeURL)) ?? Data()
        let format: PropertyListSerialization.PropertyListFormat =
            existing.starts(with: Data("bplist00".utf8)) ? .binary : .xml
        let data = try PropertyListSerialization.data(fromPropertyList: updated, format: format, options: 0)
        let temporary =
            activeURL
            .deletingLastPathComponent()
            .appendingPathComponent(".RulesActiveState-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            _ = try FileManager.default.replaceItemAt(activeURL, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw MailWriteError.ruleGrantBlocked(
                "RulesActiveState.plist could not be replaced atomically (\(error.localizedDescription)). The Mail folder grant is read-only and Mail itself owns this file. Nothing was changed."
            )
        }
    }
}

/// Shared Tier D argument schemas.
enum MailWriteSchemas {
    static let expectObject: JSONSchema = .object(
        properties: [
            "id": .integer(
                description: "The row's id, as a read returned it (or its @id string).",
                minimum: 0
            ),
            "mailbox": .string(
                description: "The message's home mailbox: an @id from mail_mailboxes_list, a role, or a name."
            ),
            "messageID": .string(description: "The message's Message-ID header."),
            "isRead": .boolean(description: "The message's read state."),
        ],
        additionalProperties: false
    )

    static let expectEach: JSONSchema = .array(
        description:
            "Optional. The row you expect each message to be, one per entry of ids, in the same order. If any message is another row, nothing changes for any of them. Leave expect out for no check: a list of any other length, an empty one included, is refused and nothing changes.",
        items: expectObject,
        minItems: 1,
        maxItems: 100
    )

    static let expectOne: JSONSchema = expectObject

    static let attachments: JSONSchema = .array(
        description: "Inline attachments: {\"name\": \"file.pdf\", \"content_base64\": \"...\"}. At most 20.",
        items: .object(
            properties: [
                "name": .string(description: "File name for the inline bytes.", maxLength: 255),
                "content_base64": .string(description: "The file's bytes, base64."),
                "contentBase64": .string(description: "The file's bytes, base64 (alternate spelling)."),
            ],
            additionalProperties: false
        ),
        maxItems: 20
    )

    static let variables: JSONSchema = .object(
        description: "Placeholder values, as {\"name\": \"value\"}. At most 50 strings."
    )

    static let requestID: JSONSchema = .string(
        description:
            "Optional. A name for this draft, 1-128 letters, digits and . _ : -, kept for seven days. Calling again with the same request_id is safe and is how to learn the outcome: it returns the draft already made instead of making a second one. If an answer is outcome_unknown or draft_state_uncertain, a draft may exist: look in Drafts before anything else. Never switch to a new request_id to get past an error.",
        maxLength: 128
    )
}
