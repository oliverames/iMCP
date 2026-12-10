import AppKit
import Envelope
import Foundation
import JSONSchema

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

/// Calendar invitations carried inside a message file.
/// Ported from MailCTL's `calendar_payloads`, `parse_vevents`, and
/// `_vevent_json` (mailctl/engine/emlx.py, Federico Viticci, MIT
/// licensed): text/calendar and application/ics parts, and `.ics`
/// attachments, decode to their VEVENTs, folded lines joined. Field
/// values pass through as the invitation wrote them.
enum MailCalendar {
    /// The calendar payloads of one message's walked parts, as texts.
    static func payloads(in parts: [MailMimePart]) -> [String] {
        parts.compactMap { part in
            let isCalendar = part.contentType == "text/calendar" || part.contentType == "application/ics"
            let isICSFile = part.filename?.lowercased().hasSuffix(".ics") ?? false
            guard isCalendar || isICSFile else { return nil }
            return MailMimeParts.decodeText(part)
        }
    }

    /// Every VEVENT one calendar payload declares, as tool values.
    static func events(inICS icsText: String) -> [Value] {
        var events: [Value] = []
        var current: [String: String] = [:]
        var key = ""
        for rawLine in icsText.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(rawLine)
            if line.hasPrefix(" "), !key.isEmpty {
                current[key] = (current[key] ?? "") + String(line.dropFirst())
                continue
            }
            if line.uppercased() == "BEGIN:VEVENT" {
                current = [:]
                key = ""
                continue
            }
            if line.uppercased() == "END:VEVENT" {
                if !current.isEmpty {
                    events.append(veventValue(current))
                }
                current = [:]
                key = ""
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            key = String(name.split(separator: ";", maxSplits: 1).first ?? "").uppercased()
            current[key] = String(line[line.index(after: colon)...])
        }
        return events
    }

    private static func veventValue(_ fields: [String: String]) -> Value {
        func field(_ name: String) -> Value {
            fields[name].map(Value.string) ?? .null
        }
        return .object([
            "source": .string("text/calendar"),
            "uid": field("UID"),
            "summary": field("SUMMARY"),
            "location": field("LOCATION"),
            "start": field("DTSTART"),
            "end": field("DTEND"),
            "description": field("DESCRIPTION"),
        ])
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

/// HTML source to text, and its `href` targets in order.
///
/// Ported from MailCTL's `_HTMLText` parser (engine/emlx.py, Federico
/// Viticci, MIT licensed), reduced to the tag walk the engine makes:
/// script and style bodies are skipped, block tags break lines, common
/// character references decode, and `<a href>` values are collected
/// separately from addresses that merely appear in the text.
enum MailHTMLText {
    /// The visible text of an HTML document, whitespace collapsed the way
    /// the engine collapses it.
    static func text(in html: String) -> String {
        let (text, _) = parse(html)
        return text
    }

    /// The `href` targets of an HTML document, in order, duplicates kept
    /// (the links reader deduplicates by URL across sources).
    static func hrefs(in html: String) -> [String] {
        parse(html).hrefs
    }

    private static func parse(_ html: String) -> (text: String, hrefs: [String]) {
        let blockTags: Set<String> = ["p", "div", "br", "tr", "li", "h1", "h2", "h3", "h4", "h5", "h6", "table"]
        let blockEndTags: Set<String> = ["p", "div", "tr", "li", "table"]
        var text = ""
        var hrefs: [String] = []
        var skipDepth = 0
        var index = html.startIndex
        while index < html.endIndex {
            if html[index] == "<" {
                guard let close = html[index...].firstIndex(of: ">") else { break }
                let inside = String(html[html.index(after: index) ..< close])
                let tag = inside.trimmingCharacters(in: .whitespaces)
                let closing = tag.hasPrefix("/")
                let name = tag.drop(while: { $0 == "/" })
                    .prefix { $0.isLetter || $0.isNumber }
                    .lowercased()
                if name == "script" || name == "style" {
                    skipDepth = closing ? max(skipDepth - 1, 0) : skipDepth + 1
                } else if skipDepth == 0 {
                    if blockTags.contains(name) && !closing {
                        text.append("\n")
                    }
                    if closing && blockEndTags.contains(name) {
                        text.append("\n")
                    }
                    if name == "a", !closing, let href = attribute("href", in: tag) {
                        hrefs.append(href)
                    }
                }
                index = html.index(after: close)
                continue
            }
            let next = html[index...].firstIndex(of: "<") ?? html.endIndex
            if skipDepth == 0 {
                text += decodeEntities(String(html[index ..< next]))
            }
            index = next
        }
        var collapsed = text.replacingOccurrences(
            of: "[ \\t\\f\\r]+",
            with: " ",
            options: .regularExpression
        )
        collapsed = collapsed.replacingOccurrences(
            of: " *\\n *",
            with: "\n",
            options: .regularExpression
        )
        collapsed = collapsed.replacingOccurrences(
            of: "\\n{3,}",
            with: "\n\n",
            options: .regularExpression
        )
        return (collapsed.trimmingCharacters(in: .whitespacesAndNewlines), hrefs)
    }

    /// One HTML attribute value from inside a tag, quoted or bare.
    private static func attribute(_ name: String, in tag: String) -> String? {
        // Search the original string case-insensitively: lowercasing can change
        // byte length (İ, K), and its indices would not address `tag`.
        guard let nameRange = tag.range(of: name, options: .caseInsensitive) else { return nil }
        var rest = tag[nameRange.upperBound...]
        rest = rest.drop(while: { $0.isWhitespace })
        guard rest.first == "=" else { return nil }
        rest = rest.dropFirst().drop(while: { $0.isWhitespace })
        guard let first = rest.first else { return nil }
        if first == "\"" || first == "'" {
            rest = rest.dropFirst()
            guard let end = rest.firstIndex(of: first) else { return nil }
            return decodeEntities(String(rest[..<end]))
        }
        let value = rest.prefix { !$0.isWhitespace && $0 != ">" && $0 != "/" }
        return value.isEmpty ? nil : decodeEntities(String(value))
    }

    /// The character references HTML text commonly carries.
    private static func decodeEntities(_ text: String) -> String {
        var result = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        // Numeric references (&#123; and &#x1F600;) decode when they name a
        // scalar; anything else stays as written.
        var decoded = ""
        var rest = result[...]
        while let start = rest.firstIndex(of: "&"), rest[start...].hasPrefix("&#") {
            decoded += rest[..<start]
            let afterMarker = rest.index(start, offsetBy: 2)
            let hex = rest[afterMarker...].hasPrefix("x") || rest[afterMarker...].hasPrefix("X")
            let digitsStart = hex ? rest.index(after: afterMarker) : afterMarker
            guard let semi = rest[digitsStart...].firstIndex(of: ";") else {
                decoded += rest[start...]
                rest = ""
                break
            }
            let digits = String(rest[digitsStart ..< semi])
            let value = Int(digits, radix: hex ? 16 : 10).flatMap { UInt32($0) }
                .flatMap { UnicodeScalar($0) }
            if let value, digits.allSatisfy({ $0.isHexDigit || !hex }) {
                decoded.append(Character(value))
            } else {
                decoded += rest[start ... semi]
            }
            rest = rest[rest.index(after: semi)...]
        }
        decoded += rest
        return decoded
    }
}

/// A short excerpt of body text around the first query term it holds.
///
/// Ported from MailCTL's `snippet` (engine/emlx.py, Federico Viticci, MIT
/// licensed): 80 characters either side, ellipses where the cut falls.
enum MailSnippet {
    static func make(text: String, terms: [String], radius: Int = 80) -> String {
        let lowered = text.lowercased()
        var found: Range<String.Index>?
        for term in terms where !term.isEmpty {
            if let range = lowered.range(of: term.lowercased()) {
                found = range
                break
            }
        }
        // Ranges are into the lowercased copy; lengths match for the ASCII
        // terms body search carries, and the offsets clamp to the text.
        var start = text.startIndex
        var end = text.endIndex
        if let found {
            let lowerOffset = lowered.distance(from: lowered.startIndex, to: found.lowerBound)
            let startOffset = max(lowerOffset - radius, 0)
            let endOffset = min(lowerOffset + radius, text.count)
            start = text.index(text.startIndex, offsetBy: startOffset, limitedBy: text.endIndex) ?? text.startIndex
            end = text.index(text.startIndex, offsetBy: endOffset, limitedBy: text.endIndex) ?? text.endIndex
        } else {
            let count = min(text.count, radius * 2)
            end = text.index(text.startIndex, offsetBy: count, limitedBy: text.endIndex) ?? text.endIndex
        }
        var piece = String(text[start ..< end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start > text.startIndex { piece = "…" + piece }
        if end < text.endIndex { piece += "…" }
        return piece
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

/// Counts the index can answer, shaped for `mail_store_stats`.
///
/// The indexed counts come from Envelope; the totals and per-mailbox unread
/// and deleted counts come from the direct index reader, totaled the way the
/// engine's `_stats_message_totals` totals them.
enum MailStoreStats {
    /// One mailbox and its indexed message count.
    struct MailboxRow: Sendable {
        let id: String
        let name: String?
        let role: MailMailboxRole?
        let indexedMessageCount: Int?
        let unreadCount: Int?
        let deletedCount: Int?
    }

    static func value(
        indexedMessageCount: Int?,
        mailboxes: [MailboxRow],
        accountCount: Int,
        totals: MailIndexTotals? = nil
    ) -> Value {
        var unavailable: [String: Value] = [
            "urgent": .string("Urgent counts are not in this report; use mail_messages_urgent."),
            "followUp": .string("Follow-up counts are not in this report; use mail_messages_follow_up."),
            "categories": .string("Category counts are not in this report; use mail_categories."),
            "generatedSummaries": .string("Summary counts are not in this report; use mail_summaries."),
        ]
        if totals == nil {
            unavailable["unread"] = .string(
                "Unread and flagged totals need the direct index reader, which could not read this store."
            )
            unavailable["flagged"] = .string(
                "Unread and flagged totals need the direct index reader, which could not read this store."
            )
        } else {
            if totals?.unread == nil {
                unavailable["unread"] = .string("This store's index has no read column to count unread by.")
            }
            if totals?.flagged == nil {
                unavailable["flagged"] = .string("This store's index has no flagged column to count by.")
            }
            if totals?.deleted == nil {
                unavailable["deleted"] = .string("This store's index has no deleted column to count by.")
            }
        }
        return [
            "indexedMessageCount": indexedMessageCount.map { Value.int($0) } ?? .null,
            "mailboxCount": .int(mailboxes.count),
            "accountCount": .int(accountCount),
            "counts": countsValue(totals: totals),
            "mailboxes": .array(
                mailboxes.map { mailbox in
                    [
                        "@id": .string(mailbox.id),
                        "name": mailbox.name.map(Value.string) ?? .null,
                        "role": mailbox.role.map { Value.string($0.rawValue) } ?? .null,
                        "indexedMessageCount": mailbox.indexedMessageCount.map { Value.int($0) } ?? .null,
                        "unreadCount": mailbox.unreadCount.map { Value.int($0) } ?? .null,
                        "deletedCount": mailbox.deletedCount.map { Value.int($0) } ?? .null,
                    ]
                }
            ),
            "unavailable": .object(unavailable),
        ]
    }

    private static func countsValue(totals: MailIndexTotals?) -> Value {
        guard let totals else { return .null }
        return .object([
            "total": .int(totals.total),
            "unread": totals.unread.map { Value.int($0) } ?? .null,
            "flagged": totals.flagged.map { Value.int($0) } ?? .null,
            "deleted": totals.deleted.map { Value.int($0) } ?? .null,
        ])
    }
}

/// The macOS permission states `mail_status` reports, read without prompting:
/// Full Disk Access as this process sees it, and Automation for Mail, which
/// macOS answers only while Mail runs. The words are the engine's
/// (`authorized`, `denied`, `undetermined`), with `not-checked` where macOS
/// has no answer to give without asking or launching something.
struct MailPermissions: Equatable, Sendable {
    var fullDiskAccess: String
    var automation: String

    static let unknown = MailPermissions(fullDiskAccess: "unknown", automation: "unknown")
}

/// Reads the permission states above for `mail_status`. Neither probe prompts:
/// Full Disk Access is a plain open attempt (the same protected path
/// `SystemPermissions` probes), and Automation is
/// `AEDeterminePermissionToAutomateTarget` with `askPermission` false, the way
/// `SystemPermissions` reads it off the main thread. Mail's own folder reads
/// need neither — they run under the granted bookmark — but every native
/// write drives Mail by Apple events, so the Automation state is what a
/// caller needs before writing.
enum MailSystemPermissions {
    static func fullDiskAccess() -> String {
        let path = FileManager.userHomeDirectoryURL
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
            .path
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return "denied" }
        close(descriptor)
        return "authorized"
    }

    static func automationMail() async -> String {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<OSStatus, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let descriptor = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
                let status = withExtendedLifetime(descriptor) {
                    AEDeterminePermissionToAutomateTarget(
                        descriptor.aeDesc,
                        AEEventClass(typeWildCard),
                        AEEventID(typeWildCard),
                        false
                    )
                }
                continuation.resume(returning: status)
            }
        }
        return switch status {
        case 0: "authorized"
        case -1743: "denied"  // errAEEventNotPermitted
        case -1744: "undetermined"  // errAEEventWouldRequireUserConsent
        default: "not-checked"  // Mail not running, or no answer macOS will give unasked
        }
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
        mailboxCount: Int?,
        indexFeatures: MailIndexFeatures? = nil,
        permissions: MailPermissions? = nil,
        accessLevel: String = "read",
        accountsGrantAvailable: Bool? = nil
    ) -> Value {
        func feature(_ available: Bool, _ reason: String? = nil) -> Value {
            var entry: [String: Value] = ["available": .bool(available)]
            if let reason { entry["reason"] = .string(reason) }
            return .object(entry)
        }
        let readReason =
            readable ? nil : "The Mail index is not readable. Switch Mail off and on to select ~/Library/Mail."
        let envelopeReason = "The Envelope index does not expose this yet."
        // The direct index reader's schema, when it probed successfully. A
        // feature is available only when the column or table it reads is there.
        func indexFeature(_ present: Bool, _ column: String) -> Value {
            if !readable { return feature(false, readReason) }
            guard indexFeatures != nil else { return feature(false, envelopeReason) }
            return present
                ? feature(true)
                : feature(false, "This store's index has no \(column), so this cannot be read.")
        }
        let remindReason: String?
        if !readable {
            remindReason = readReason
        } else if let indexFeatures, indexFeatures.readLater {
            remindReason =
                "Remind Me entries come from remindMe.plist joined by message_id, unioned with read_later_date rows read directly from the index."
        } else if indexFeatures != nil {
            remindReason =
                "Remind Me entries come from remindMe.plist, joined by scanning for message_id hashes. This store's index has no read_later_date column to union."
        } else {
            remindReason =
                "Remind Me entries come from remindMe.plist, joined by scanning for message_id hashes. The read_later_date union is not exposed by the Envelope index."
        }
        let unsubscribeReason: String?
        if !readable {
            unsubscribeReason = readReason
        } else if let indexFeatures, indexFeatures.unsubscribeType {
            unsubscribeReason =
                "List-Unsubscribe targets, recorded decisions, and the index unsubscribe_type bitmask are all read."
        } else if indexFeatures != nil {
            unsubscribeReason =
                "List-Unsubscribe targets and recorded decisions are read. This store's index has no unsubscribe_type column."
        } else {
            unsubscribeReason =
                "List-Unsubscribe targets and recorded decisions are read; the index unsubscribe_type bitmask is not exposed by Envelope."
        }
        let permissions = permissions ?? .unknown
        let ruleToggleAvailable = true
        let ruleToggleReason: String? = nil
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
            "permissions": [
                "fullDiskAccess": .string(permissions.fullDiskAccess),
                "automation": .string(permissions.automation),
            ],
            "mailboxes": mailboxCount.map { Value.int($0) } ?? .null,
            "accessLevel": .string(accessLevel),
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
                "unsubscribeInfo": feature(readable, unsubscribeReason),
                "flagged": indexFeature(indexFeatures?.flagged ?? false, "messages.flagged column"),
                "threads": indexFeature(indexFeatures?.conversationID ?? false, "messages.conversation_id column"),
                "attachmentFetch": feature(
                    readable && indexFeatures != nil,
                    readable ? (indexFeatures == nil ? envelopeReason : nil) : readReason
                ),
                "categories": indexFeature(
                    indexFeatures?.modelCategory ?? false,
                    "message_global_data.model_category column"
                ),
                "subcategory": indexFeature(
                    indexFeatures?.modelSubcategory ?? false,
                    "message_global_data.model_subcategory column"
                ),
                "highImpact": indexFeature(
                    indexFeatures?.modelHighImpact ?? false,
                    "message_global_data.model_high_impact column"
                ),
                "temporary": indexFeature(
                    indexFeatures?.categoryIsTemporary ?? false,
                    "message_global_data.category_is_temporary column"
                ),
                "generatedSummaries": indexFeature(
                    indexFeatures?.generatedSummaries ?? false,
                    "generated_summary column or generated_summaries table"
                ),
                "timeSensitive": indexFeature(indexFeatures?.isUrgent ?? false, "messages.is_urgent column"),
                "followUp": indexFeature(
                    indexFeatures?.followUp ?? false,
                    "message_global_data follow-up date columns"
                ),
                "remindMe": feature(readable, remindReason),
                "sendLater": indexFeature(
                    indexFeatures?.sendLaterDate ?? false,
                    "message_global_data.send_later_date column"
                ),
                "ruleToggle": feature(ruleToggleAvailable, ruleToggleReason),
                "events": indexFeature(indexFeatures?.eventsTable ?? false, "events table"),
                "querySearch": feature(
                    readable,
                    readable
                        ? "The Boolean query language compiles to the index directly; body search scans at most 500 candidates."
                        : readReason
                ),
                "inboxCategories": feature(readable, readReason),
                "drafts": feature(readable, readReason),
                "messageShow": feature(readable, readReason),
                "messageInfo": feature(readable, readReason),
                "accountsDatabase": accountsGrantAvailable.map {
                    feature(
                        $0,
                        $0
                            ? "Accounts4.sqlite account records are read inside the Accounts folder grant."
                            : "No Accounts folder grant is saved. Grant ~/Library/Accounts in Settings > Mail to read account names, types and special-mailbox settings; until then accounts come from the Envelope index only."
                    )
                }
                    ?? feature(
                        false,
                        "Account records in ~/Library/Accounts/Accounts4.sqlite need a separate read-only grant (Settings > Mail); until then accounts come from the Envelope index only."
                    ),
                "richLinks": indexFeature(indexFeatures?.richLinksTables ?? false, "rich_links tables"),
                "serverMessages": indexFeature(
                    indexFeatures?.serverMessagesTable ?? false,
                    "server_messages table"
                ),
                "recipientsTable": indexFeature(indexFeatures?.recipientsTable ?? false, "recipients table"),
                "dataDetection": feature(false, "Data detection is not decoded by the native tools yet."),
                "bodyIndex": feature(
                    readable,
                    readable
                        ? "Deliberate: there is no native body search index to build, update or drop; body search runs on demand over Envelope and message contents (bounded scans). The engine's optional body index (its index build/update/drop commands) is dropped with the engine."
                        : readReason
                ),
                "biome": feature(false, "Biome data is not decoded."),
                "vips": feature(
                    readable,
                    readable
                        ? "VIPs and VIP mailboxes are read from VIPs.plist and VIPMailboxes.plist in the Mail folder."
                        : readReason
                ),
                "flags": feature(
                    readable,
                    readable
                        ? "Flag mailboxes are read from FlagMailboxes.plist; flag colour names come from Mail's preferences when they are readable."
                        : readReason
                ),
                "businesses": indexFeature(indexFeatures?.businessesTable ?? false, "businesses table"),
                "senders": indexFeature(indexFeatures?.sendersTable ?? false, "senders table"),
                "storeSchema": feature(
                    readable,
                    readable
                        ? "The store schema census (tables, columns, counts and properties) is read from the index."
                        : readReason
                ),
                "attachmentSave": feature(
                    readable,
                    readable
                        ? "Deliberate: attachments are returned as bytes by mail_attachment_fetch; saving them into a caller-named directory is not offered, because a directory a client names bypasses iMCP's read roots. The engine's attachments --save is dropped with the engine."
                        : readReason
                ),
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
                check(
                    name: "Automation (Mail)",
                    ok: permissions.automation == "authorized",
                    detail:
                        permissions.automation == "authorized"
                        ? "macOS permits iMCP+ to control Mail, so native writes can run."
                        : "Automation for Mail is \(permissions.automation). Native writes drive Mail by Apple events and need it authorized; reads do not.",
                    fix: permissions.automation == "authorized"
                        ? nil
                        : "Open Mail once, then allow iMCP+ in System Settings > Privacy & Security > Automation. macOS asks the first time a write runs."
                ),
                check(
                    name: "Full Disk Access",
                    ok: permissions.fullDiskAccess == "authorized",
                    detail:
                        permissions.fullDiskAccess == "authorized"
                        ? "iMCP+ as a process sees protected folders."
                        : "Full Disk Access is \(permissions.fullDiskAccess) as iMCP+ itself sees it. Native Mail reads do not need it: they run under the granted Mail folder bookmark. The engine's host needed it; if a native read still fails, grant the Mail folder again in Settings > Mail.",
                    fix: permissions.fullDiskAccess == "authorized"
                        ? nil
                        : "Only if a read fails: grant Full Disk Access to iMCP+ in System Settings > Privacy & Security > Full Disk Access, then quit and reopen iMCP+."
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
/// `unwrap_ubiquitous`, `decode_rules`, `decode_signatures`,
/// `decode_smart_mailboxes`, `decode_vips`, `decode_vip_mailboxes`,
/// `decode_flag_mailboxes`, and `apply_flag_names` (engine/plists.py),
/// plus the keyed-archiver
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
    static let vipsName = "VIPs.plist"
    static let vipMailboxesName = "VIPMailboxes.plist"
    static let flagMailboxesName = "FlagMailboxes.plist"

    /// The first present, non-empty value among keys, as Python's `or`
    /// chain in the engine's VIP entry decoder reads.
    private static func firstNonEmpty(_ keys: [String], in dict: [String: Any]) -> Any? {
        for key in keys {
            if let value = dict[key], !(value is NSNull) {
                if let text = value as? String, text.isEmpty { continue }
                return value
            }
        }
        return nil
    }

    /// One VIP entry, as the engine's `_as_vip_entry` reports it: the key,
    /// the email it names (from the entry's own fields, else the key), the
    /// display name, and any remaining fields under `raw`. Ported from
    /// engine/plists.py (Federico Viticci, MIT licensed).
    private static func vipEntry(key: Any?, entry: Any?) -> Value {
        if let dict = entry as? [String: Any] {
            let email: Any? =
                firstNonEmpty(["email", "address", "EmailAddress"], in: dict) ?? (key as? String)
            let name = firstNonEmpty(["name", "displayName", "Name"], in: dict)
            var object: [String: Value] = [
                "key": value(from: key),
                "email": value(from: email),
                "name": value(from: name),
            ]
            let known: Set<String> = ["email", "address", "EmailAddress", "name", "displayName", "Name"]
            let extra = dict.filter { !known.contains($0.key) }
            if !extra.isEmpty {
                object["raw"] = .object(extra.mapValues { value(from: $0) })
            }
            return .object(object)
        }
        if let text = entry as? String {
            let keyIsEmail = (key as? String)?.contains("@") ?? false
            let looksLikeEmail = text.contains("@")
            let email: Any? = keyIsEmail ? key : (looksLikeEmail ? text : key)
            let name: Any? = keyIsEmail || !looksLikeEmail ? text : nil
            return .object([
                "key": value(from: key),
                "email": value(from: email),
                "name": value(from: name),
            ])
        }
        return .object([
            "key": value(from: key),
            "email": value(from: key as? String),
            "name": value(from: entry),
        ])
    }

    /// The VIP list from VIPs.plist, as the engine's `decode_vips`
    /// reports it: a list of entries, from a list, a ubiquitous
    /// dictionary, or a plain dictionary plist. Ported from
    /// engine/plists.py (Federico Viticci, MIT licensed).
    static func vips(in plist: Any?) -> [Value] {
        guard let plist, !(plist is NSNull) else { return [] }
        if let list = plist as? [Any] {
            return list.map { item in
                let key = (item as? [String: Any])?["email"]
                return vipEntry(key: key, entry: item)
            }
        }
        if plist is [String: Any] {
            return unwrapUbiquitous(plist).map { vipEntry(key: $0.key, entry: $0.value) }
        }
        return []
    }

    /// The VIP mailbox unread counts from VIPMailboxes.plist, as the
    /// engine's `decode_vip_mailboxes` reports them. Ported from
    /// engine/plists.py (Federico Viticci, MIT licensed).
    static func vipMailboxes(in plist: Any?) -> [Value] {
        guard let plist, !(plist is NSNull) else { return [] }
        return unwrapUbiquitous(plist).map { key, entry in
            let payload = entry as? [String: Any]
            let unread = payload?["MailboxUnreadCount"] ?? payload?["unreadCount"] ?? (payload == nil ? entry : nil)
            return .object([
                "mailbox": value(from: key),
                "unreadCount": value(from: unread ?? 0),
            ])
        }
    }

    /// The flag mailboxes from FlagMailboxes.plist, as the engine's
    /// `decode_flag_mailboxes` reports them: the numeric flag id parsed
    /// from a `flag-<n>` key when the key carries one, sorted by id then
    /// key. Ported from engine/plists.py (Federico Viticci, MIT licensed).
    static func flagMailboxes(in plist: Any?) -> [Value] {
        guard let plist, !(plist is NSNull) else { return [] }
        var mapping = unwrapUbiquitous(plist)
        if let nested = mapping["mailboxes"] as? [String: Any] {
            mapping = nested
        }
        var entries: [(id: Int?, key: String, value: Value)] = []
        for (key, entry) in mapping {
            let payload = entry as? [String: Any]
            let unread = payload?["MailboxUnreadCount"] ?? payload?["unreadCount"] ?? (payload == nil ? entry : nil)
            var flagID: Int?
            if key.hasPrefix("flag-") {
                flagID = Int(key.dropFirst("flag-".count))
            }
            entries.append(
                (
                    id: flagID,
                    key: key,
                    value: .object([
                        "id": flagID.map(Value.int) ?? .null,
                        "key": .string(key),
                        "unreadCount": value(from: unread ?? 0),
                    ])
                )
            )
        }
        entries.sort {
            ($0.id ?? .max, $0.key) < ($1.id ?? .max, $1.key)
        }
        return entries.map(\.value)
    }

    /// Flag names from Mail's preferences attached to flag mailbox rows:
    /// the name for a flag id (or its `flag-<n>` key, or its decimal
    /// text) gains `name` and `nameSource: prefs`. Names come only from
    /// prefs; when prefs are unreadable the rows stand without them.
    /// Ported from `apply_flag_names` (engine/plists.py, Federico
    /// Viticci, MIT licensed).
    static func applyingFlagNames(_ flags: [Value], prefs: Any?) -> [Value] {
        guard let prefsDict = prefs as? [String: Any],
            let namesDict = prefsDict["FlagNames"] as? [String: Any]
        else { return flags }
        var names: [String: Any] = [:]
        for (key, value) in namesDict {
            names[keyString(key)] = value
        }
        return flags.map { flag in
            guard var object = flag.objectValue else { return flag }
            var found: Any?
            if case .int(let flagID) = object["id"] {
                found = names["\(flagID)"]
            }
            if found == nil, case .string(let key) = object["key"] {
                found = names[key]
            }
            if found == nil, case .int(let flagID) = object["id"] {
                found = names["\(flagID)"]
            }
            if let found {
                object["name"] = value(from: found)
                object["nameSource"] = .string("prefs")
                return .object(object)
            }
            return flag
        }
    }

    /// The sender addresses Mail keeps as VIPs, for `is:vip` query matches.
    ///
    /// Ported from MailCTL's `decode_vips` and `vip_addresses`
    /// (engine/plists.py, Federico Viticci, MIT licensed): the plist is a
    /// ubiquitous dictionary (or a plain one, or a list) of entries whose
    /// email, address, or key names the VIP.
    static func vipAddresses(in plist: Any?) -> [String]? {
        guard let plist, !(plist is NSNull) else { return nil }
        func email(key: Any?, value: Any?) -> String? {
            if let dict = value as? [String: Any] {
                for field in ["email", "address", "EmailAddress"] {
                    if let text = dict[field] as? String, text.contains("@") { return text }
                }
                if let keyText = key as? String, keyText.contains("@") { return keyText }
                return nil
            }
            if let text = value as? String {
                if text.contains("@") { return text }
                if let keyText = key as? String, keyText.contains("@") { return keyText }
                return nil
            }
            if let keyText = key as? String, keyText.contains("@") { return keyText }
            return nil
        }
        var addresses: [String] = []
        if let list = plist as? [Any] {
            for item in list {
                let key = (item as? [String: Any])?["email"] ?? (item as? [String: Any])?["address"]
                if let address = email(key: key, value: item) {
                    addresses.append(address)
                }
            }
            return addresses
        }
        let mapping = unwrapUbiquitous(plist)
        if mapping.isEmpty, !(plist is [String: Any]) { return nil }
        for (key, value) in mapping {
            if let address = email(key: key, value: value) {
                addresses.append(address)
            }
        }
        return addresses
    }

    /// The VIP entries `mail_vips_list` reports, as the engine's
    /// `decode_vips` (engine/plists.py, Federico Viticci, MIT licensed)
    /// reads them: a ubiquitous or plain dictionary, or a list, of entries
    /// whose email, address, or key names the VIP. Extra fields a
    /// dictionary entry carries ride along under `raw`.

    /// The VIP mailboxes and their unread counts, as the engine's
    /// `decode_vip_mailboxes` reads VIPMailboxes.plist.

    /// The flag mailboxes and their unread counts, as the engine's
    /// `decode_flag_mailboxes` reads FlagMailboxes.plist: the `mailboxes`
    /// dictionary when the plist nests one, entries sorted by flag id.

    /// Attaches the flag colour names Mail's preferences carry, as the
    /// engine's `apply_flag_names` does: by flag id, then by key, then by
    /// the id as text. A flag with no recorded name keeps no `name`.
    static func applyFlagNames(flags: [Value], prefs: Any?) -> [Value] {
        guard let prefsDict = prefs as? [String: Any],
            let names = prefsDict["FlagNames"] as? [String: Any]
        else { return flags }
        return flags.map { flag in
            guard var object = flag.objectValue else { return flag }
            let flagID = object["id"]?.intValue
            let key = object["key"]?.stringValue
            var name: Any?
            if let flagID, let byID = names["\(flagID)"] {
                name = byID
            } else if let key, let byKey = names[key] {
                name = byKey
            }
            if let name {
                object["name"] = value(from: name)
                object["nameSource"] = .string("prefs")
            }
            return .object(object)
        }
    }

    /// A dictionary key as a tool `Value` (a string stays a string).
    private static func valueFromKey(_ key: Any?) -> Value {
        guard let key, !(key is NSNull) else { return .null }
        if let text = key as? String { return .string(text) }
        return value(from: key)
    }

    /// A plist value as a tool `Value`. Data becomes its base64 text.
    /// Depth-capped: past 64 levels the rest reads as null rather than
    /// recursing a corrupt or crafted plist to a stack overflow.
    static func value(from plist: Any?) -> Value {
        value(from: plist, depth: 0)
    }

    private static func value(from plist: Any?, depth: Int) -> Value {
        guard let plist, !(plist is NSNull), depth <= 64 else { return .null }
        if let dict = plist as? [String: Any] {
            return .object(dict.mapValues { value(from: $0, depth: depth + 1) })
        }
        if let array = plist as? [Any] {
            return .array(array.map { value(from: $0, depth: depth + 1) })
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
        var remaining = 100_000
        if let root = top["root"] {
            return resolveUID(root, objects: objects, seen: [], depth: 0, remaining: &remaining)
        }
        return resolveUID(top, objects: objects, seen: [], depth: 0, remaining: &remaining)
    }

    /// Depth- and work-capped: `seen` stops cycles on one path, but a DAG of
    /// shared UIDs re-expands per path, so total resolutions are budgeted too.
    private static func resolveUID(
        _ object: Any,
        objects: [Any],
        seen: Set<Int>,
        depth: Int,
        remaining: inout Int
    ) -> Any? {
        guard depth <= 64, remaining > 0 else { return nil }
        remaining -= 1
        if let index = keyedArchiverUIDIndex(object) {
            guard !seen.contains(index), objects.indices.contains(index) else { return nil }
            return resolveUID(
                objects[index],
                objects: objects,
                seen: seen.union([index]),
                depth: depth + 1,
                remaining: &remaining
            )
        }
        if let dict = object as? [String: Any] {
            if let string = dict["NS.string"] {
                return resolveUID(string, objects: objects, seen: seen, depth: depth + 1, remaining: &remaining)
            }
            if dict["NSString"] != nil, dict["NSAttributes"] != nil || dict["$class"] != nil,
                let text = dict["NSString"]
            {
                return resolveUID(text, objects: objects, seen: seen, depth: depth + 1, remaining: &remaining)
            }
            if let keys = dict["NS.keys"] as? [Any], let values = dict["NS.objects"] as? [Any] {
                var out: [String: Any] = [:]
                for (key, value) in zip(keys, values) {
                    guard
                        let resolvedKey = resolveUID(
                            key,
                            objects: objects,
                            seen: seen,
                            depth: depth + 1,
                            remaining: &remaining
                        ),
                        let resolvedValue = resolveUID(
                            value,
                            objects: objects,
                            seen: seen,
                            depth: depth + 1,
                            remaining: &remaining
                        )
                    else { continue }
                    out[keyString(resolvedKey)] = resolvedValue
                }
                return out
            }
            if dict["NS.keys"] == nil, let values = dict["NS.objects"] as? [Any] {
                // An archived array: the engine's other walk
                // (`unarchive_keyed`) resolves this shape to the list.
                return values.compactMap {
                    resolveUID($0, objects: objects, seen: seen, depth: depth + 1, remaining: &remaining)
                }
            }
            var out: [String: Any] = [:]
            for (key, value) in dict where !["$class", "$classes", "$classname"].contains(key) {
                if let resolved = resolveUID(
                    value,
                    objects: objects,
                    seen: seen,
                    depth: depth + 1,
                    remaining: &remaining
                ) {
                    out[key] = resolved
                }
            }
            return out
        }
        if let array = object as? [Any] {
            return array.compactMap {
                resolveUID($0, objects: objects, seen: seen, depth: depth + 1, remaining: &remaining)
            }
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
            return .int(Int(clamping: number))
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
            var request = Envelope.Message.FetchRequest(limit: mailMaximumLimit)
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

    /// What the index itself says about one message's unsubscribe_type.
    enum IndexType: Sendable, Equatable {
        /// The store's index has no readable column (or the reader could not run).
        case notExposed
        /// The column exists; the value is the stored code, or nil when unset.
        case value(Int64?)
    }

    /// The unsubscribe read side for one message's headers.
    static func infoValue(
        id: String,
        headers: [(name: String, value: String)],
        decisions: [Decision],
        indexType: IndexType = .notExposed
    ) -> Value {
        func header(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name.lowercased() }?.value
        }
        let sender = header("From")
        let listID = header("List-Id")
        var object: [String: Value] = [
            "@id": .string(id),
            "targets": .array(
                targets(in: header("List-Unsubscribe")).map { target in
                    ["type": .string(target.type), "uri": .string(target.uri)]
                }
            ),
            "oneClickHeader": .bool(isOneClick(header: header("List-Unsubscribe-Post"))),
            "listId": listID.map(Value.string) ?? .null,
            "sender": sender.map(Value.string) ?? .null,
            "decision": lookup(decisions, listID: listID, sender: sender),
        ]
        switch indexType {
        case .notExposed:
            object["type"] = decodeType(code: nil)
            object["unavailable"] = .object([
                "unsubscribeType": .string(
                    "This store's index has no readable unsubscribe_type column, so type reports no code; targets come from the message headers."
                )
            ])
        case .value(let code):
            object["type"] = decodeType(code: code.map(Int.init))
        }
        return .object(object)
    }
}
