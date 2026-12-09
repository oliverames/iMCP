import AppKit
import Foundation
import Envelope
import OSLog

// Parts of this file are ported from MailCTL by Federico Viticci (MIT licensed):
// the mailbox-role heuristic table (engine/accounts.py) and the body URL
// extraction (engine/emlx.py). Each port says so again where it lands.

private let log = Logger.service("mail")
private let defaultMailDirectoryURL = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Mail")
private let mailDirectoryBookmarkKey = "me.mattt.iMCP.mailDirectoryBookmark"
private let defaultLimit = 30
private let maximumLimit = 100

final class MailService: NSObject, Service, NSOpenSavePanelDelegate, Sendable {
    static let shared = MailService()

    /// The Mail folder to read when no folder is bookmarked.
    private let mailDirectoryURL: URL

    /// The store for the most recently resolved Mail folder URL.
    /// A store runs one operation at a time, so concurrent reads wait their turn.
    private let currentStore = OSAllocatedUnfairLock<Envelope.Store?>(initialState: nil)

    /// Creates a service for a Mail folder.
    /// - Parameter mailDirectoryURL: The Mail folder to read when no folder is bookmarked.
    ///   The default is `~/Library/Mail`.
    init(mailDirectoryURL: URL? = nil) {
        self.mailDirectoryURL = mailDirectoryURL ?? defaultMailDirectoryURL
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
                "Report how native Mail reading stands, without reading any message: whether the Mail index is readable, the store name, the mailbox count when the index reads, and which native features (mailbox list, search views, message read, headers, body, links, attachment list, accounts, stats, compose) are available, with a reason for each that is not. This is iMCP+'s own answer to the engine's doctor and capabilities tools, which it replaces. Native Mail writes are not available yet; the features the Envelope index does not expose (flagged, urgent, follow-up, Remind Me, categories, generated summaries) say so.",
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
            name: "mail_messages_search",
            description:
                "Search local sender and subject metadata. Filters combine with AND; newest first. To get the next page, pass nextCursor as cursor with the same filters. Does not search bodies or download messages. Sync status is unknown; empty results do not prove the server mailbox is empty. view picks a named list: recent (every mailbox, the default), unread, inbox (mailboxes guessed to be the inbox), or drafts (mailboxes guessed to be drafts). The inbox and drafts guesses use the mailbox name, so a custom-named inbox or drafts mailbox is missed; those views scan up to 2000 messages to fill the page and report no scope count.",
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
                    "mailbox": .string(
                        description:
                            "The @id string from mail_mailboxes_list, for example \"V10:12\". Do not use the url field."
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
                        description: "Maximum messages to return",
                        default: .int(defaultLimit),
                        minimum: 1,
                        maximum: maximumLimit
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
            if let mailbox = arguments["mailbox"], !mailbox.isNull {
                request.mailboxID = try self.mailboxID(from: mailbox)
            }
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

            let view = try self.mailView(in: arguments)
            if view == .unread {
                if request.isRead == true {
                    throw MailError.invalidArgument("view unread cannot be combined with isRead true")
                }
                request.isRead = false
            }

            let fetchRequest = request
            if let role = view.role {
                return try await self.roleViewSearch(fetchRequest, role: role)
            }
            return try await self.withStore { store in try await store.search(fetchRequest).value }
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

    /// Searches for a role view (inbox or drafts) by scanning pages newest-first
    /// and keeping the messages whose home mailbox guesses to that role.
    /// The scan stops when the requested limit is filled, the stream ends,
    /// or 2000 messages have been scanned; a stopped scan's cursor continues it.
    private func roleViewSearch(
        _ baseRequest: Envelope.Message.FetchRequest,
        role: MailMailboxRole
    ) async throws -> Value {
        let limit = baseRequest.limit
        guard (1 ... maximumLimit).contains(limit) else {
            throw MailToolError(underlying: Envelope.Message.FetchRequest.ValidationError.limitOutOfRange)
        }
        return try await withStore { store in
            let mailboxes = try await store.mailboxes()
            let rolesByRowID = MailViews.rolesByMailboxRowID(
                mailboxes.map { ($0.id.rowID, $0.role) }
            )
            var request = baseRequest
            request.limit = maximumLimit
            var collected: [Envelope.Message] = []
            var lastScanned: Envelope.Message?
            var exhausted = false
            var scanned = 0
            while collected.count < limit, scanned < MailViews.maximumRoleViewScan {
                let page = try await store.search(request)
                scanned += page.records.count
                for message in page.records {
                    lastScanned = message
                    let row = MailViews.Row(mailboxRowID: message.id.mailboxID, isRead: message.isRead)
                    if MailViews.matches(row, role: role, rolesByRowID: rolesByRowID) {
                        collected.append(message)
                        if collected.count >= limit { break }
                    }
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
            return Envelope.Store.SearchResult.pageValue(
                records: collected,
                nextCursor: nextCursor,
                indexedMessageCount: nil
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
                false,
                "Native Mail writes are not available yet; changing mail needs Mail itself, which the native tools do not drive."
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
                "categories": feature(false, envelopeReason),
                "subcategory": feature(false, envelopeReason),
                "highImpact": feature(false, envelopeReason),
                "temporary": feature(false, envelopeReason),
                "generatedSummaries": feature(false, envelopeReason),
                "timeSensitive": feature(false, envelopeReason),
                "followUp": feature(false, envelopeReason),
                "remindMe": feature(false, envelopeReason),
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
        indexedMessageCount: Int?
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
            "itemListElement": .array(records.map(\.value)),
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
