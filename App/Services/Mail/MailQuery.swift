import Foundation

// MARK: - Boolean search query (read-parity slice)

/// The search query grammar and its compilation to parameterized SQL over
/// the Envelope Index.
///
/// Ported from MailCTL's `query.py` and `dates.py` (Federico Viticci, MIT
/// licensed): the tokenizer (quotes, `-` negation, `key:value` filters,
/// unknown tokens refused as invalid_query), every filter's SQL over the
/// messages/subjects/addresses/recipients/attachments/labels and
/// message_global_data tables, `is:`/`has:` values, category codes, and
/// the size/age/day parsers. Where the engine emits SQL naming a column a
/// store does not record and lets the query fail, the native compiler
/// disables that one predicate with a `predicate_disabled:<name>`
/// warning instead, so one missing column cannot fail a whole search;
/// the caller names disabled predicates under `unavailable`. Free words
/// match subjects here; in body mode they are handed back as
/// free/excluded text for the bounded content scan.
enum MailQuery {
    struct Token: Equatable, Sendable {
        enum Kind: Sendable, Equatable {
            case text
            case filter(String)
        }

        let kind: Kind
        let value: String
        let negated: Bool
    }

    struct Compiled: Sendable {
        var clauses: [String] = []
        var bindings: [MailIndexBinding] = []
        var warnings: [String] = []
        var freeText: [String] = []
        var excludedText: [String] = []

        /// The clauses as one AND string, `1 = 1` when nothing narrows.
        var clause: String {
            clauses.isEmpty ? "1 = 1" : clauses.map { "(\($0))" }.joined(separator: " AND ")
        }
    }

    static let prefixes: Set<String> = [
        "from", "sender", "to", "cc", "subject", "category", "subcategory",
        "mailbox", "in", "label", "account", "is", "has", "filename",
        "larger", "smaller", "before", "after", "on", "newer-than", "older-than",
    ]

    static let isValues: Set<String> = [
        "unread", "read", "flagged", "vip", "urgent", "time-sensitive",
        "high-impact", "temporary", "uncategorized", "draft", "answered",
        "forwarded", "junk",
    ]

    static let hasValues: Set<String> = ["attachment", "link", "summary", "ics", "unsubscribe"]

    static let categoryCodes: [String: Int64?] = [
        "primary": 0,
        "transactions": 1,
        "updates": 2,
        "promotions": 3,
        "uncategorized": nil,
    ]

    static let subcategoryCodes: [String: Int64] = [
        "unknown": 0,
        "personal": 1,
        "promotions": 2,
        "social": 3,
        "transaction": 4,
        "news": 5,
        "others": 6,
        "unsupported_language": 7,
        "system_account": 8,
    ]

    static func invalidQuery(_ message: String, token: String? = nil) -> MailError {
        if let token {
            return .invalidArgument("invalid_query: \(message) (token: \(token))")
        }
        return .invalidArgument("invalid_query: \(message)")
    }

    /// Splits a query into words and filters, as the engine's `tokenize`:
    /// whitespace separates, `"..."` quotes a phrase (backslash escapes
    /// the next character), a leading `-` negates, and a word whose key
    /// before the first colon is not a known prefix is refused.
    static func tokenize(_ query: String) throws -> [Token] {
        let chars = Array(query)
        var tokens: [Token] = []
        var index = 0
        func readQuoted() throws -> String {
            // chars[index] is the opening quote.
            index += 1
            var value = ""
            while index < chars.count {
                let character = chars[index]
                if character == "\\" {
                    if index + 1 < chars.count {
                        value.append(chars[index + 1])
                        index += 2
                    } else {
                        value.append("\\")
                        index += 1
                    }
                    continue
                }
                if character == "\"" {
                    index += 1
                    return value
                }
                value.append(character)
                index += 1
            }
            throw invalidQuery("unterminated quote")
        }
        func readWord() throws -> String {
            var value = ""
            while index < chars.count, !chars[index].isWhitespace {
                if chars[index] == "\"", let last = value.last, last != ":" {
                    break
                }
                if chars[index] == "\"" {
                    value += try readQuoted()
                    break
                }
                value.append(chars[index])
                index += 1
            }
            return value
        }
        while index < chars.count {
            while index < chars.count, chars[index].isWhitespace {
                index += 1
            }
            if index >= chars.count { break }
            var negated = false
            if chars[index] == "-" {
                negated = true
                index += 1
                if index >= chars.count || chars[index].isWhitespace {
                    throw invalidQuery("dangling negation", token: "-")
                }
            }
            if chars[index] == "\"" {
                let phrase = try readQuoted()
                tokens.append(Token(kind: .text, value: phrase, negated: negated))
                continue
            }
            let word = try readWord()
            if word.isEmpty { continue }
            if let colon = word.firstIndex(of: ":") {
                let key = String(word[..<colon]).lowercased()
                var rest = String(word[word.index(after: colon)...])
                guard prefixes.contains(key) else {
                    throw invalidQuery("unknown token: \(key)", token: word)
                }
                if rest.isEmpty, index < chars.count, chars[index] == "\"" {
                    rest = try readQuoted()
                } else if rest.count >= 2, rest.hasPrefix("\""), rest.hasSuffix("\"") {
                    rest = String(rest.dropFirst().dropLast())
                }
                if rest.isEmpty {
                    throw invalidQuery("empty value for \(key)", token: word)
                }
                tokens.append(Token(kind: .filter(key), value: rest, negated: negated))
            } else {
                tokens.append(Token(kind: .text, value: word, negated: negated))
            }
        }
        return tokens
    }

    /// Compiles a query against one store's schema. `body` sends free
    /// words to the text lists instead of subject clauses, for the
    /// bounded body scan; filters compile the same either way.
    static func compile(_ query: String, context: MailQueryContext, body: Bool = false) throws -> Compiled {
        var compiled = Compiled()
        // Warnings collect apart from `compiled` itself: the is:/has:
        // helpers take `compiled` inout, and a closure over it would
        // conflict with that access at runtime.
        var disabledWarnings: [String] = []
        let schema = context.schema
        func negate(_ sql: String, _ negated: Bool) -> String {
            negated ? "NOT (\(sql))" : sql
        }
        func disabled(_ name: String) {
            disabledWarnings.append("predicate_disabled:\(name)")
        }
        func like(_ value: String) -> String {
            let escaped =
                value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            return "%\(escaped)%"
        }
        func mgdExists(_ predicate: String) -> String {
            "EXISTS (SELECT 1 FROM message_global_data mgd2 WHERE mgd2.ROWID = m.global_message_id AND \(predicate))"
        }
        func membership(ids: [Int64], labelsToo: Bool) -> (String, [MailIndexBinding]) {
            if ids.isEmpty { return ("0 = 1", []) }
            let marks = ids.map { _ in "?" }.joined(separator: ", ")
            let physical = "m.mailbox IN (\(marks))"
            let hasLabels =
                schema.hasTable("labels")
                && schema.hasColumn("labels", "message_id")
                && schema.hasColumn("labels", "mailbox_id")
            if labelsToo, hasLabels {
                let labeled =
                    "EXISTS (SELECT 1 FROM labels l WHERE l.message_id = m.ROWID AND l.mailbox_id IN (\(marks)))"
                return (
                    "\(physical) OR \(labeled)", ids.map(MailIndexBinding.integer) + ids.map(MailIndexBinding.integer)
                )
            }
            return (physical, ids.map(MailIndexBinding.integer))
        }
        func hasMessageColumn(_ column: String) -> Bool {
            schema.hasColumn("messages", column)
        }

        for token in try tokenize(query) {
            switch token.kind {
            case .text:
                if body {
                    if token.negated {
                        compiled.excludedText.append(token.value)
                    } else {
                        compiled.freeText.append(token.value)
                    }
                } else {
                    compiled.freeText.append(token.value)
                    if !schema.hasTable("subjects") || !hasMessageColumn("subject") {
                        disabled("text")
                    } else {
                        let sql =
                            "EXISTS (SELECT 1 FROM subjects subj WHERE subj.ROWID = m.subject AND subj.subject LIKE ? ESCAPE '\\')"
                        compiled.clauses.append(negate(sql, token.negated))
                        compiled.bindings.append(.text(like(token.value)))
                    }
                }
            case .filter(let key):
                let value = token.value
                let negated = token.negated
                switch key {
                case "from", "sender":
                    if !schema.hasTable("addresses") || !hasMessageColumn("sender")
                        || !schema.hasColumn("addresses", "address")
                    {
                        disabled(key)
                    } else {
                        let comment =
                            schema.hasColumn("addresses", "comment")
                            ? "addr.comment LIKE ? ESCAPE '\\'" : "0 = 1"
                        let sql =
                            "EXISTS (SELECT 1 FROM addresses addr WHERE addr.ROWID = m.sender AND (addr.address LIKE ? ESCAPE '\\' OR \(comment)))"
                        compiled.clauses.append(negate(sql, negated))
                        let needle = like(value)
                        compiled.bindings.append(.text(needle))
                        if schema.hasColumn("addresses", "comment") {
                            compiled.bindings.append(.text(needle))
                        }
                    }
                case "to", "cc":
                    if !schema.hasTable("recipients") || !schema.hasTable("addresses")
                        || !schema.hasColumn("recipients", "message")
                        || !schema.hasColumn("recipients", "address")
                    {
                        disabled(key)
                    } else {
                        let comment =
                            schema.hasColumn("addresses", "comment")
                            ? "addr.comment LIKE ? ESCAPE '\\'" : "0 = 1"
                        let sql =
                            "EXISTS (SELECT 1 FROM recipients rcp JOIN addresses addr ON addr.ROWID = rcp.address WHERE rcp.message = m.ROWID AND rcp.type = ? AND (addr.address LIKE ? ESCAPE '\\' OR \(comment)))"
                        compiled.clauses.append(negate(sql, negated))
                        compiled.bindings.append(.integer(key == "to" ? 0 : 1))
                        let needle = like(value)
                        compiled.bindings.append(.text(needle))
                        if schema.hasColumn("addresses", "comment") {
                            compiled.bindings.append(.text(needle))
                        }
                    }
                case "subject":
                    if !schema.hasTable("subjects") || !hasMessageColumn("subject") {
                        disabled(key)
                    } else {
                        let sql =
                            "EXISTS (SELECT 1 FROM subjects subj WHERE subj.ROWID = m.subject AND subj.subject LIKE ? ESCAPE '\\')"
                        compiled.clauses.append(negate(sql, negated))
                        compiled.bindings.append(.text(like(value)))
                    }
                case "category":
                    let name = value.lowercased()
                    guard let code = categoryCodes[name] else {
                        throw invalidQuery("unknown category: \(value)", token: "category:\(value)")
                    }
                    if !schema.hasColumn("message_global_data", "model_category")
                        || !hasMessageColumn("global_message_id")
                    {
                        disabled("category")
                    } else if let code {
                        compiled.clauses.append(negate(mgdExists("mgd2.model_category = ?"), negated))
                        compiled.bindings.append(.integer(code))
                    } else {
                        let sql =
                            "NOT EXISTS (SELECT 1 FROM message_global_data mgd2 WHERE mgd2.ROWID = m.global_message_id AND mgd2.model_category IS NOT NULL)"
                        compiled.clauses.append(negate(sql, negated))
                    }
                case "subcategory":
                    let name = value.lowercased()
                    guard let code = subcategoryCodes[name] else {
                        throw invalidQuery("unknown subcategory: \(value)", token: "subcategory:\(value)")
                    }
                    if !schema.hasColumn("message_global_data", "model_subcategory")
                        || !hasMessageColumn("global_message_id")
                    {
                        disabled("subcategory")
                    } else {
                        compiled.clauses.append(negate(mgdExists("mgd2.model_subcategory = ?"), negated))
                        compiled.bindings.append(.integer(code))
                    }
                case "mailbox", "in":
                    let ids = try context.resolveMailbox(value)
                    let (sql, bindings) = membership(ids: ids, labelsToo: true)
                    compiled.clauses.append(negate(sql, negated))
                    compiled.bindings += bindings
                case "label":
                    if !schema.hasTable("labels")
                        || !schema.hasColumn("labels", "message_id")
                        || !schema.hasColumn("labels", "mailbox_id")
                    {
                        disabled("label")
                    } else {
                        let ids = try context.resolveLabel(value)
                        if ids.isEmpty {
                            compiled.clauses.append(negate("0 = 1", negated))
                        } else {
                            let marks = ids.map { _ in "?" }.joined(separator: ", ")
                            let sql =
                                "EXISTS (SELECT 1 FROM labels l WHERE l.message_id = m.ROWID AND l.mailbox_id IN (\(marks)))"
                            compiled.clauses.append(negate(sql, negated))
                            compiled.bindings += ids.map(MailIndexBinding.integer)
                        }
                    }
                case "account":
                    let ids = try context.resolveAccount(value)
                    let (sql, bindings) = membership(ids: ids, labelsToo: true)
                    compiled.clauses.append(negate(sql, negated))
                    compiled.bindings += bindings
                case "is":
                    try compileIs(
                        value: value,
                        negated: negated,
                        context: context,
                        compiled: &compiled,
                        negate: negate,
                        mgdExists: mgdExists,
                        disabled: disabled
                    )
                case "has":
                    try compileHas(
                        value: value,
                        negated: negated,
                        context: context,
                        compiled: &compiled,
                        negate: negate,
                        mgdExists: mgdExists,
                        disabled: disabled
                    )
                case "filename":
                    if !schema.hasTable("attachments")
                        || !schema.hasColumn("attachments", "message")
                        || !schema.hasColumn("attachments", "name")
                    {
                        disabled("filename")
                    } else {
                        let sql =
                            "EXISTS (SELECT 1 FROM attachments att WHERE att.message = m.ROWID AND att.name LIKE ? ESCAPE '\\')"
                        compiled.clauses.append(negate(sql, negated))
                        compiled.bindings.append(.text(like(value)))
                    }
                case "larger", "smaller":
                    let size: Int64
                    do {
                        size = try parseSize(value)
                    } catch let error as MailError {
                        if case .invalidArgument(let message) = error {
                            throw invalidQuery(
                                String(message.dropFirst("mail_query: ".count)),
                                token: "\(key):\(value)"
                            )
                        }
                        throw error
                    }
                    if !hasMessageColumn("size") {
                        disabled(key)
                    } else {
                        compiled.clauses.append(
                            negate("m.size \(key == "larger" ? ">" : "<") ?", negated)
                        )
                        compiled.bindings.append(.integer(size))
                    }
                case "before", "after", "on":
                    let (start, end): (Int64, Int64)
                    do {
                        (start, end) = try localDayBounds(value)
                    } catch let error as MailError {
                        if case .invalidArgument(let message) = error {
                            throw invalidQuery(
                                String(message.dropFirst("mail_query: ".count)),
                                token: "\(key):\(value)"
                            )
                        }
                        throw error
                    }
                    if key == "before" {
                        compiled.clauses.append(negate("m.date_received < ?", negated))
                        compiled.bindings.append(.integer(start))
                    } else if key == "after" {
                        compiled.clauses.append(negate("m.date_received >= ?", negated))
                        compiled.bindings.append(.integer(start))
                    } else {
                        compiled.clauses.append(
                            negate("m.date_received >= ? AND m.date_received < ?", negated)
                        )
                        compiled.bindings.append(.integer(start))
                        compiled.bindings.append(.integer(end))
                    }
                case "newer-than", "older-than":
                    let seconds: Int64
                    do {
                        seconds = try parseAge(value)
                    } catch let error as MailError {
                        if case .invalidArgument(let message) = error {
                            throw invalidQuery(
                                String(message.dropFirst("mail_query: ".count)),
                                token: "\(key):\(value)"
                            )
                        }
                        throw error
                    }
                    let cutoff = Int64(context.now.timeIntervalSince1970) - seconds
                    let sql = key == "newer-than" ? "m.date_received >= ?" : "m.date_received < ?"
                    compiled.clauses.append(negate(sql, negated))
                    compiled.bindings.append(.integer(cutoff))
                default:
                    throw invalidQuery("unknown token: \(key)", token: key)
                }
            }
        }
        compiled.warnings.append(contentsOf: disabledWarnings)
        return compiled
    }

    private static func compileIs(
        value: String,
        negated: Bool,
        context: MailQueryContext,
        compiled: inout Compiled,
        negate: (String, Bool) -> String,
        mgdExists: (String) -> String,
        disabled: (String) -> Void
    ) throws {
        let schema = context.schema
        let lowered = value.lowercased()
        guard isValues.contains(lowered) else {
            throw invalidQuery("unknown is: token: \(value)", token: "is:\(value)")
        }
        func columnDisabled(_ table: String, _ column: String) -> Bool {
            if !schema.hasColumn(table, column) {
                disabled("is:\(lowered)")
                return true
            }
            return false
        }
        switch lowered {
        case "unread":
            if !columnDisabled("messages", "read") {
                compiled.clauses.append(negate("m.read = 0", negated))
            }
        case "read":
            if !columnDisabled("messages", "read") {
                compiled.clauses.append(negate("m.read = 1", negated))
            }
        case "flagged":
            if !columnDisabled("messages", "flagged") {
                compiled.clauses.append(negate("m.flagged = 1", negated))
            }
        case "urgent", "time-sensitive":
            if !columnDisabled("messages", "is_urgent") {
                compiled.clauses.append(negate("m.is_urgent = 1", negated))
            }
        case "high-impact":
            if columnDisabled("message_global_data", "model_high_impact")
                || !schema.hasColumn("messages", "global_message_id")
            {
                if schema.hasColumn("message_global_data", "model_high_impact") {
                    disabled("is:high-impact")
                }
            } else {
                compiled.clauses.append(negate(mgdExists("mgd2.model_high_impact = 1"), negated))
            }
        case "temporary":
            if columnDisabled("message_global_data", "category_is_temporary")
                || !schema.hasColumn("messages", "global_message_id")
            {
                if schema.hasColumn("message_global_data", "category_is_temporary") {
                    disabled("is:temporary")
                }
            } else {
                compiled.clauses.append(negate(mgdExists("mgd2.category_is_temporary = 1"), negated))
            }
        case "uncategorized":
            if columnDisabled("message_global_data", "model_category")
                || !schema.hasColumn("messages", "global_message_id")
            {
                if schema.hasColumn("message_global_data", "model_category") {
                    disabled("is:uncategorized")
                }
            } else {
                let sql =
                    "NOT EXISTS (SELECT 1 FROM message_global_data mgd2 WHERE mgd2.ROWID = m.global_message_id AND mgd2.model_category IS NOT NULL)"
                compiled.clauses.append(negate(sql, negated))
            }
        case "draft":
            var parts: [String] = []
            var bindings: [MailIndexBinding] = []
            if schema.hasColumn("messages", "flags") {
                parts.append("(m.flags & 64) != 0")
            }
            if !context.draftMailboxIDs.isEmpty {
                let marks = context.draftMailboxIDs.map { _ in "?" }.joined(separator: ", ")
                parts.append("m.mailbox IN (\(marks))")
                bindings += context.draftMailboxIDs.map(MailIndexBinding.integer)
            }
            if parts.isEmpty {
                disabled("is:draft")
            } else {
                compiled.clauses.append(negate(parts.joined(separator: " OR "), negated))
                compiled.bindings += bindings
            }
        case "answered":
            if !columnDisabled("messages", "flags") {
                compiled.clauses.append(negate("(m.flags & 4) != 0", negated))
            }
        case "forwarded":
            if !columnDisabled("messages", "flags") {
                compiled.clauses.append(negate("(m.flags & 256) != 0", negated))
            }
        case "junk":
            var parts: [String] = []
            var bindings: [MailIndexBinding] = []
            if schema.hasTable("server_messages"),
                schema.hasColumn("server_messages", "message"),
                schema.hasColumn("server_messages", "junk_level")
            {
                parts.append(
                    "EXISTS (SELECT 1 FROM server_messages sm WHERE sm.message = m.ROWID AND sm.junk_level = 2)"
                )
            }
            if !context.junkMailboxIDs.isEmpty {
                let marks = context.junkMailboxIDs.map { _ in "?" }.joined(separator: ", ")
                parts.append("m.mailbox IN (\(marks))")
                bindings += context.junkMailboxIDs.map(MailIndexBinding.integer)
            }
            if parts.isEmpty {
                disabled("is:junk")
            } else {
                compiled.clauses.append(negate(parts.joined(separator: " OR "), negated))
                compiled.bindings += bindings
            }
        case "vip":
            guard let addresses = context.vipAddresses, !addresses.isEmpty else {
                compiled.clauses.append(negated ? "1 = 1" : "0 = 1")
                return
            }
            if !schema.hasTable("addresses") || !schema.hasColumn("messages", "sender")
                || !schema.hasColumn("addresses", "address")
            {
                disabled("is:vip")
                return
            }
            let marks = addresses.map { _ in "?" }.joined(separator: ", ")
            let sql =
                "EXISTS (SELECT 1 FROM addresses addr WHERE addr.ROWID = m.sender AND addr.address COLLATE NOCASE IN (\(marks)))"
            compiled.clauses.append(negate(sql, negated))
            compiled.bindings += addresses.map(MailIndexBinding.text)
        default:
            break
        }
    }

    private static func compileHas(
        value: String,
        negated: Bool,
        context: MailQueryContext,
        compiled: inout Compiled,
        negate: (String, Bool) -> String,
        mgdExists: (String) -> String,
        disabled: (String) -> Void
    ) throws {
        let schema = context.schema
        let lowered = value.lowercased()
        guard hasValues.contains(lowered) else {
            throw invalidQuery("unknown has: token: \(value)", token: "has:\(value)")
        }
        switch lowered {
        case "attachment":
            if schema.hasTable("attachments") && schema.hasColumn("attachments", "message") {
                compiled.clauses.append(
                    negate(
                        "EXISTS (SELECT 1 FROM attachments att WHERE att.message = m.ROWID)",
                        negated
                    )
                )
            } else if schema.hasColumn("messages", "flags") {
                compiled.clauses.append(
                    negate(
                        "((m.flags >> 10) & 63) != 0 AND ((m.flags >> 10) & 63) != 63",
                        negated
                    )
                )
            } else {
                disabled("has:attachment")
            }
        case "link":
            if !schema.hasTable("message_rich_links")
                || !schema.hasColumn("message_rich_links", "global_message_id")
                || !schema.hasColumn("messages", "global_message_id")
            {
                disabled("has:link")
            } else {
                compiled.clauses.append(
                    negate(
                        "EXISTS (SELECT 1 FROM message_rich_links mrl WHERE mrl.global_message_id = m.global_message_id)",
                        negated
                    )
                )
            }
        case "summary":
            var parts: [String] = []
            if schema.hasColumn("messages", "summary") {
                parts.append("m.summary IS NOT NULL")
            }
            if schema.hasColumn("message_global_data", "generated_summary")
                && schema.hasColumn("messages", "global_message_id")
            {
                parts.append(mgdExists("mgd2.generated_summary IS NOT NULL"))
            }
            if parts.isEmpty {
                disabled("has:summary")
            } else {
                compiled.clauses.append(negate(parts.joined(separator: " OR "), negated))
            }
        case "ics":
            if !schema.hasTable("events") || !schema.hasColumn("events", "message_id") {
                disabled("has:ics")
            } else {
                compiled.clauses.append(
                    negate(
                        "EXISTS (SELECT 1 FROM events ev WHERE ev.message_id = m.ROWID)",
                        negated
                    )
                )
            }
        case "unsubscribe":
            if !schema.hasColumn("messages", "unsubscribe_type") {
                disabled("has:unsubscribe")
            } else {
                compiled.clauses.append(negate("m.unsubscribe_type IS NOT NULL", negated))
            }
        default:
            break
        }
    }

    // MARK: Date and size parsers (engine/dates.py)

    /// One local day as epoch bounds: inclusive local midnight and the
    /// exclusive next midnight, for a `YYYY-MM-DD` day only.
    static func localDayBounds(_ text: String) throws -> (start: Int64, end: Int64) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: "^\\d{4}-\\d{2}-\\d{2}$"),
            regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
        else {
            throw MailError.invalidArgument("mail_query: invalid day: '\(trimmed)'")
        }
        let parts = trimmed.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else {
            throw MailError.invalidArgument("mail_query: invalid day: '\(trimmed)'")
        }
        let calendar = Calendar.current
        guard let startDate = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
            calendar.component(.year, from: startDate) == parts[0],
            calendar.component(.month, from: startDate) == parts[1],
            calendar.component(.day, from: startDate) == parts[2],
            let endDate = calendar.date(byAdding: .day, value: 1, to: startDate)
        else {
            throw MailError.invalidArgument("mail_query: day out of range: '\(trimmed)'")
        }
        return (Int64(startDate.timeIntervalSince1970), Int64(endDate.timeIntervalSince1970))
    }

    /// An age span (`7d`, `2w`, `1m`) in seconds; `1m` is 30 days.
    static func parseAge(_ text: String) throws -> Int64 {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: "^(\\d+)([dwm])$", options: [.caseInsensitive]),
            let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
            let countRange = Range(match.range(at: 1), in: trimmed),
            let unitRange = Range(match.range(at: 2), in: trimmed),
            let count = Int64(trimmed[countRange])
        else {
            throw MailError.invalidArgument("mail_query: invalid age: '\(trimmed)'")
        }
        // Bound before multiplying: an operand near Int64.max would trap on
        // overflow before the days guard below could run.
        let unit = trimmed[unitRange].lowercased()
        let factor: Int64 = unit == "w" ? 7 : unit == "m" ? 30 : 1
        guard count <= 10_000_000 / factor else {
            throw MailError.invalidArgument(
                "mail_query: age out of range: '\(String(trimmed.prefix(40)))'"
            )
        }
        let days = count * factor
        return days * 86_400
    }

    /// A byte size (`500k`, `2m`, `1.5KiB`) in bytes.
    static func parseSize(_ text: String) throws -> Int64 {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let regex = try? NSRegularExpression(
                pattern: "^(\\d+(?:\\.\\d+)?)\\s*([kmgt]i?b?|b)?$",
                options: [.caseInsensitive]
            ),
            let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
            let amountRange = Range(match.range(at: 1), in: trimmed),
            let amount = Double(trimmed[amountRange])
        else {
            throw MailError.invalidArgument("mail_query: invalid size: '\(trimmed)'")
        }
        var suffix = ""
        if match.range(at: 2).location != NSNotFound, let suffixRange = Range(match.range(at: 2), in: trimmed) {
            suffix = trimmed[suffixRange].lowercased()
        }
        let multipliers: [String: Double] = [
            "": 1, "b": 1, "k": 1_000, "kb": 1_000, "kib": 1_024,
            "m": 1_000_000, "mb": 1_000_000, "mib": 1_048_576,
            "g": 1_000_000_000, "gb": 1_000_000_000, "gib": 1_073_741_824,
            "t": 1_000_000_000_000, "tb": 1_000_000_000_000, "tib": 1_099_511_627_776,
        ]
        guard let multiplier = multipliers[suffix] else {
            throw MailError.invalidArgument("mail_query: invalid size: '\(trimmed)'")
        }
        let size = amount * multiplier
        guard size.isFinite, size < 9.223_372_036_854_776e18 else {
            throw MailError.invalidArgument("mail_query: invalid size: '\(trimmed)'")
        }
        return Int64(size)
    }
}

/// What the query compiler needs besides the schema: mailbox, account and
/// label resolvers over the mailboxes the index lists, the sender
/// addresses Mail keeps as VIPs, and the role mailbox rows `is:draft` and
/// `is:junk` fall back to.
struct MailQueryContext {
    let schema: MailIndexSchema
    var resolveMailbox: (String) throws -> [Int64]
    var resolveAccount: (String) throws -> [Int64]
    var resolveLabel: (String) throws -> [Int64]
    var vipAddresses: [String]?
    var junkMailboxIDs: [Int64] = []
    var draftMailboxIDs: [Int64] = []
    var now: Date = Date()
}
