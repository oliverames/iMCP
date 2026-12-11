import AppKit
import Envelope
import Foundation
import JSONSchema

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
    case mailNotRunning(String)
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

    /// Whether Mail provably did nothing: the Apple event was not permitted,
    /// Mail was not running, user consent was required, or the script never compiled.
    var isProvablyNothing: Bool {
        switch self {
        case .automationDenied, .mailNotRunning, .messageNotFound:
            return true
        case .scriptFailedNumber(let number, _):
            guard let number else { return true }
            return number == Int(errAEEventNotPermitted) || number == -1744 || number == -600
        default:
            return false
        }
    }

    /// Whether a batch write should stop immediately instead of sending remaining
    /// messages to Mail (TCC denial, consent required, Mail not running, or timeout).
    var isFatalBatchError: Bool {
        switch self {
        case .automationDenied, .mailNotRunning:
            return true
        case .scriptFailedNumber(let number, _):
            guard let number else { return false }
            return number == Int(errAEEventNotPermitted)
                || number == -1744
                || number == -600
                || number == -1712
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
        case .mailNotRunning(let message):
            return "mail_not_running: \(message)"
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
    var globalMessageID: Int64?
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
                "expect names \(key), which is not checked here. Use id, gid, mailbox, messageID, or isRead."
            )
        }
        guard !object.isEmpty else {
            throw MailError.invalidArgument(
                "an expect entry names nothing; give id, gid, mailbox, messageID, or isRead, or leave expect out"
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
        if let gidValue = object["gid"] {
            if let number = gidValue.intValue {
                expectation.globalMessageID = Int64(number)
            } else if let string = gidValue.stringValue {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = trimmed.hasPrefix("gid:") ? String(trimmed.dropFirst(4)) : trimmed
                guard let parsed = Int64(body) else {
                    throw MailError.invalidArgument("expect.gid must be an integer or gid:<n>")
                }
                expectation.globalMessageID = parsed
            } else {
                throw MailError.invalidArgument("expect.gid has the wrong type")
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
        if let globalMessageID {
            if let actual = snapshot.globalMessageID {
                if actual != globalMessageID {
                    problems.append("expected gid \(globalMessageID), found \(actual)")
                }
            } else {
                problems.append("expected gid \(globalMessageID), but the index records none")
            }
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
    let globalMessageID: Int64?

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
        mailboxPathParts: [String] = [],
        globalMessageID: Int64? = nil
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
        self.globalMessageID = globalMessageID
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
            ),
            globalMessageID: nil
        )
    }

    init(row: MailIndexMessageRow, mailboxRow: MailMailboxSnapshot, versionURL: URL) {
        let fullSubject: String? =
            switch (row.subjectPrefix, row.subject) {
            case (let prefix?, let body?) where !prefix.isEmpty:
                body.hasPrefix(prefix) ? body : prefix + body
            case (_, let body?):
                body
            case (let prefix?, nil) where !prefix.isEmpty:
                prefix
            default:
                nil
            }
        self.init(
            envelopeID: row.idText,
            store: row.storeName,
            rowID: row.rowID,
            mailboxRowID: row.mailboxRowID ?? mailboxRow.rowID,
            mailboxURL: row.mailboxURL ?? mailboxRow.url,
            subject: fullSubject,
            sender: row.senderAddress,
            date: row.dateReceived ?? .distantPast,
            isRead: row.isRead ?? false,
            messageID: row.messageIDHeader ?? row.messageIDHash,
            accountID: mailboxRow.accountID,
            accountEmail: mailboxRow.accountEmail,
            mailboxName: mailboxRow.name,
            mailboxRole: mailboxRow.role,
            mailboxPathParts: MailMailboxPath.parts(
                url: mailboxRow.url ?? row.mailboxURL,
                name: mailboxRow.name,
                versionURL: versionURL
            ),
            globalMessageID: row.globalMessageID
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
    /// Loaded account records (including special-mailbox mappings like Archive), when readable.
    var accountDirectory: MailAccountDirectory? = nil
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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = extract(trimmed)
        // The raw text must be the one address itself, or a display name with
        // that single address in angle brackets. Anything else — a comma list,
        // a second address after the brackets, extra tokens before a bare
        // address — names more (or other) recipients than `extract` returns,
        // and validating only the extracted token would bless the whole string.
        if trimmed.contains("<") || trimmed.contains(">") {
            guard trimmed.hasSuffix(">"),
                trimmed.filter({ $0 == "<" }).count == 1,
                trimmed.filter({ $0 == ">" }).count == 1,
                let open = trimmed.firstIndex(of: "<"),
                !trimmed[..<open].contains(",")
            else { return false }
        } else {
            guard trimmed == address, !trimmed.contains(",") else { return false }
        }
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
        var abortedByFatalError: String?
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
            if let abortReason = abortedByFatalError {
                row["changed"] = .bool(false)
                row["verified"] = .bool(false)
                row["code"] = .string("batch_aborted")
                row["message"] = .string(
                    "Skipped because an earlier Mail error stopped the batch (\(abortReason)). Nothing was changed for this message."
                )
                results.append(.object(row))
                continue
            }
            if action.isMove, let destination,
                destination.mailboxRowID == snapshot.mailboxRowID
                    || (destinationAccounts[index]?.name.caseInsensitiveCompare(scriptAccounts[index].name)
                        == .orderedSame
                        && destination.pathText.caseInsensitiveCompare(snapshot.mailboxPathText) == .orderedSame)
            {
                row["changed"] = .bool(false)
                row["verified"] = .bool(true)
                row["code"] = .string("already_there")
                row["message"] = .string("The message is already in \(destination.pathText).")
                results.append(.object(row))
                continue
            }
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
                        let flaggedAfter: Bool? =
                            fields[5] == "true" ? true : (fields[5] == "false" ? false : nil)
                        verified = flaggedAfter == flag
                        row["verified"] = .bool(verified)
                        row["flagged"] = flaggedAfter.map(Value.bool) ?? .null
                    case .setRead(let read):
                        let readAfter: Bool? =
                            fields[4] == "true" ? true : (fields[4] == "false" ? false : nil)
                        verified = readAfter == read
                        if let reread = await rereadIsRead(snapshot) {
                            row["envelopeIsRead"] = .bool(reread)
                            if reread != read {
                                verified = false
                            }
                        }
                        row["verified"] = .bool(verified)
                    case .archive, .move:
                        let leafMatches =
                            !fields[6].isEmpty
                            && fields[6].lowercased() == (destination?.leaf.lowercased() ?? "")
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
                if error.isFatalBatchError {
                    abortedByFatalError = error.localizedDescription
                }
            } catch {
                row["changed"] = .null
                row["verified"] = .null
                row["code"] = .string("outcome_unknown")
                row["cause"] = .string(String(describing: error))
                row["message"] = .string(
                    "The change was sent to Mail and no answer says what came of it (\(error.localizedDescription)). Look at the message in Mail before trying again; repeat the command only for messages that did not change. A moved message has a new id."
                )
                if let writeError = error as? MailWriteError, writeError.isFatalBatchError {
                    abortedByFatalError = writeError.localizedDescription
                }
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

    /// The account's archive mailbox, checking `MailAccountsDirectory`
    /// special-mailbox records first and falling back to the heuristic
    /// `row.role == .archive`.
    static func archiveDestination(for snapshot: MailMessageSnapshot, in context: MailWriteContext) throws
        -> MailDestination
    {
        func sameAccount(_ row: MailMailboxSnapshot) -> Bool {
            if let actual = snapshot.accountID, let theirs = row.accountID {
                return actual.lowercased() == theirs.lowercased()
            }
            if let actual = snapshot.accountEmail, let theirs = row.accountEmail {
                return actual.lowercased() == theirs.lowercased()
            }
            return false
        }
        let accountMailboxes = context.mailboxes.filter(sameAccount)
        if let directory = context.accountDirectory {
            let record =
                snapshot.accountID.flatMap { directory.account(id: $0) }
                ?? snapshot.accountEmail.flatMap { directory.firstMatch(token: $0) }
            if let record, record.roles["archive"] != nil {
                let explicit = accountMailboxes.filter { row in
                    let path = MailMailboxPath.parts(
                        url: row.url,
                        name: row.name,
                        versionURL: context.versionURL
                    ).joined(separator: "/")
                    return record.role(forPath: path, name: row.name) == .archive
                }
                if explicit.count == 1, let only = explicit.first {
                    return MailDestination(row: only, versionURL: context.versionURL)
                }
            }
        }
        let candidates = accountMailboxes.filter { $0.role == .archive }
        guard candidates.count == 1, let only = candidates.first else {
            throw MailWriteError.mailboxUnknown(
                "iMCP+ does not know which mailbox archives mail for the account \(snapshot.accountEmail ?? snapshot.accountID ?? "this message belongs to"). Name one with the mailbox argument. Nothing was changed."
            )
        }
        return MailDestination(row: only, versionURL: context.versionURL)
    }

    /// Shows one message in Apple Mail and reports it back.
    ///
    /// Identity is the Tier D one: the record resolves in its home mailbox by
    /// ROWID with subject/sender/received-second and Message-ID verification
    /// (`resolveInMail`), refuses when ambiguous or mismatched, and the
    /// opening script re-verifies inside Mail before it opens anything. That
    /// reaches messages with no Message-ID header, which a `message://` deep
    /// link cannot name (the engine's `open` refuses those); the deep link is
    /// still reported when the index carries a header.
    static func open(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        guard let snapshot = context.snapshots.first, context.snapshots.count == 1 else {
            throw MailError.invalidArgument("open takes exactly one message")
        }
        let accountRows = try MailScriptAccount.list(
            from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
        )
        let scriptAccount = try MailScriptAccounts.match(
            indexAccountID: snapshot.accountID,
            email: snapshot.accountEmail,
            in: accountRows
        )
        let mailID = try await resolveInMail(
            runner: runner,
            snapshot: snapshot,
            accountName: scriptAccount.name
        )
        let fields = try await runner.run(
            MailScript.source,
            calling: MailScript.openMessage(
                account: scriptAccount.name,
                path: snapshot.mailboxPathText,
                id: mailID,
                snapshot: snapshot
            )
        )
        guard let outcome = fields.first else {
            throw MailWriteError.scriptFailed("Mail returned no open answer")
        }
        switch outcome {
        case "ok":
            break
        case "notfound":
            throw MailWriteError.messageNotFound(
                "Mail no longer has that message in \(snapshot.mailboxPathText), so nothing was opened. Search again with mail_messages_search."
            )
        case "mismatch":
            let subject = fields.count > 1 ? fields[1] : ""
            let sender = fields.count > 2 ? fields[2] : ""
            throw MailWriteError.expectationFailed(
                "Mail's message \(mailID) no longer matches the index record (\"\(subject)\" from \(sender)), so nothing was opened. Read the message again, then repeat."
            )
        default:
            throw MailWriteError.scriptFailed("Mail returned an unexpected open answer")
        }
        let deepLink =
            snapshot.messageID.flatMap { MailMessageID.looksLikeHeader($0) ? $0 : nil }
            .flatMap { MailIndexMessageRow.deepLink(messageIDHeader: $0) }
        return [
            "status": .string("ok"),
            "id": .string(snapshot.envelopeID),
            "rowID": .int(Int(snapshot.rowID)),
            "opened": .bool(true),
            "verified": .bool(true),
            "deepLink": deepLink.map(Value.string) ?? .null,
            "account": .string(scriptAccount.name),
            "mailbox": .string(snapshot.mailboxPathText),
            "subject": .string(snapshot.subjectText),
        ]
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
            calling: MailScript.messageHeader(
                account: accountName,
                path: snapshot.mailboxPathText,
                id: mailID,
                header: "Message-ID"
            )
        )
        return fields.first ?? ""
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

/// Turning a Mail rule on or off through Apple Mail scripting, reading back
/// `enabled of r` to verify.
enum MailRuleToggle {
    static func setEnabled(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        name: String,
        enabled: Bool
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        guard !name.isEmpty else {
            throw MailError.invalidArgument("name (the rule's exact name) is required")
        }
        let fields = try await runner.run(
            MailScript.source,
            calling: MailScript.setRuleEnabled(name: name, enabled: enabled)
        )
        guard fields.count == 3 else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected rule answer")
        }
        func parseBool(_ text: String) -> Bool? {
            if text == "true" { return true }
            if text == "false" { return false }
            return nil
        }
        switch fields[0] {
        case "notfound":
            throw MailWriteError.ruleNotFound("Apple Mail has no rule called \(name). Nothing was changed.")
        case "ambiguous":
            let count = Int(fields[1]) ?? 2
            throw MailWriteError.ruleAmbiguous(
                "Apple Mail has \(count) rules called \(name). Rename one in Mail first. Nothing was changed."
            )
        case "already_there":
            let state = parseBool(fields[1]) ?? enabled
            return [
                "status": .string("ok"),
                "changed": .bool(false),
                "code": .string("already_there"),
                "rule": ["name": .string(name)],
                "enabled": .bool(enabled),
                "before": .bool(state),
                "after": .bool(state),
                "verified": .bool(true),
            ]
        case "ok":
            let before = parseBool(fields[1])
            let after = parseBool(fields[2])
            let verified = after == enabled
            return [
                "status": .string(verified ? "ok" : "partial"),
                "changed": .bool(true),
                "rule": ["name": .string(name)],
                "enabled": .bool(enabled),
                "before": before.map(Value.bool) ?? .null,
                "after": after.map(Value.bool) ?? .null,
                "verified": .bool(verified),
            ]
        default:
            throw MailWriteError.scriptFailed("Mail returned an unexpected rule answer")
        }
    }
}

/// Shared Tier D argument schemas.
enum MailWriteSchemas {
    static let expectObject: JSONSchema = .object(
        properties: [
            "id": .anyOf([
                .integer(
                    description: "The row's id, as a read returned it.",
                    minimum: 0
                ),
                .string(
                    description: "The row's @id string or numeric id, as a read returned it."
                ),
            ]),
            "gid": .anyOf([
                .integer(description: "The message's global id as an integer."),
                .string(description: "The message's global id as a gid:<n> string."),
            ]),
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
