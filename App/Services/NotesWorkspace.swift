import Foundation

// The pure half of the native workspace tools (`notes_query_workspace` in
// NotesWorkspaceTools.swift): the smart-folder query translation, the counts,
// activity grid, view filtering, paging, mentions, and image budgets the
// engine's workspace reads answer with (notesctl/workspace.py in the bundled
// engine; Federico Viticci, MIT licensed, as with the Boolean query port in
// NotesQuery.swift). These functions take plain values, not a database, so
// tests can build the inputs. The journaled dispatcher lives in
// NotesWorkspaceMutate.swift.

// MARK: - Errors

/// A workspace query the service refuses, with the engine's error code.
struct WorkspaceQueryError: LocalizedError {
    let code: String
    let message: String

    var errorDescription: String? { message }
}

// MARK: - Smart folders: stored queryJSON to Boolean text

/// A stored smart-folder filter mapped the way the engine's store maps it:
/// a type, a value, an optional display name, and `raw` for a stored shape
/// that has no mapping (which the term step then refuses).
private struct WorkspaceSmartEntry {
    var type: String
    var value: Value?
    var name: String?
    var isRaw = false
}

/// Translates a smart folder's stored queryJSON into Boolean query text, as
/// the engine's `smart_folder_query` does: the stored tree rather than a
/// flattened filter list, the folder's account as the first term, and a
/// refusal (`smart_folder_unsupported`) for any clause with no exact Boolean
/// equivalent instead of a widened or narrowed result.
///
/// Store shapes TopoText doesn't resolve are taken as stored: a tag filter's
/// standardized value stands in for its display name (the Boolean evaluator
/// compares tags case-insensitively, so the match is the same), and a folder
/// filter resolves its stored identifier through `folderNamesByIdentifier`.
///
/// - Parameters:
///   - queryText: The stored queryJSON text of the smart folder.
///   - accountName: The smart folder's account name, or `nil` when unknown.
///   - accountNames: Every account's name, to refuse an account that Notes
///     can't name exactly (missing, quoted, or ambiguous).
///   - folderNamesByIdentifier: Folder names keyed by folder identifier.
///   - folderNames: Every folder's name, to refuse a name more than one
///     folder has.
///   - today: The day relative ranges count back from (injectable for tests).
func workspaceSmartFolderBooleanQuery(
    queryText: String,
    accountName: String?,
    accountNames: [String],
    folderNamesByIdentifier: [String: String],
    folderNames: [String],
    today: Date = Date()
) throws -> String {
    func unsupported(_ reason: String) -> WorkspaceQueryError {
        WorkspaceQueryError(code: "smart_folder_unsupported", message: "Smart folder cannot be shown here: \(reason).")
    }
    guard let decoded = try? JSONDecoder().decode(Value.self, from: Data(queryText.utf8)),
        let root = decoded.objectValue, let type = root["type"]?.objectValue
    else {
        throw unsupported("its stored query is not readable")
    }
    let context = WorkspaceSmartContext(
        folderNamesByIdentifier: folderNamesByIdentifier,
        folderNames: folderNames,
        today: Calendar.current.startOfDay(for: today)
    )
    let expression = try workspaceSmartNode(.object(type), context: context, depth: 0)
    guard let accountName, !accountName.isEmpty, !accountName.contains("\""),
        accountNames.filter({ $0.caseInsensitiveCompare(accountName) == .orderedSame }).count == 1
    else {
        throw unsupported("its account cannot be named exactly")
    }
    let scope = "account:\"\(accountName)\""
    return expression.map { "\(scope) AND \($0)" } ?? scope
}

private struct WorkspaceSmartContext {
    var folderNamesByIdentifier: [String: String]
    var folderNames: [String]
    var today: Date
}

private func workspaceSmartUnsupported(_ reason: String) -> WorkspaceQueryError {
    WorkspaceQueryError(code: "smart_folder_unsupported", message: "Smart folder cannot be shown here: \(reason).")
}

/// One stored clause as Boolean text; `nil` means "no constraint".
private func workspaceSmartNode(
    _ node: Value,
    context: WorkspaceSmartContext,
    depth: Int
) throws -> String? {
    guard depth <= 40 else { throw workspaceSmartUnsupported("its query is nested too deeply") }
    guard let object = node.objectValue, !object.isEmpty else {
        throw workspaceSmartUnsupported("it has an unreadable clause")
    }
    var parts: [String] = []
    // Keys in sorted order: a JSON object has no order here, and a stable
    // term order keeps the translated text (and its tests) deterministic.
    // AND commutes, so the match is the engine's either way.
    for (key, value) in object.sorted(by: { $0.key < $1.key }) {
        if key == "and" || key == "or" {
            guard let clauses = value.arrayValue else {
                throw workspaceSmartUnsupported("its \(key) clause is not a list")
            }
            let children = try clauses.map { try workspaceSmartNode($0, context: context, depth: depth + 1) }
            let terms = children.compactMap { $0 }
            if key == "or", terms.count != children.count {
                throw workspaceSmartUnsupported("an any-of clause contains an unconditional branch")
            }
            if terms.isEmpty {
                if key == "or" { throw workspaceSmartUnsupported("an any-of clause is empty") }
                continue
            }
            parts.append(
                terms.count == 1 ? terms[0] : "(" + terms.joined(separator: " \(key.uppercased()) ") + ")"
            )
        } else if key == "not" {
            guard let child = try workspaceSmartNode(value, context: context, depth: depth + 1) else {
                throw workspaceSmartUnsupported("it excludes every note")
            }
            parts.append("(NOT \(child))")
        } else if key == "deleted" {
            guard value.boolValue == false else {
                throw workspaceSmartUnsupported("it matches deleted notes")
            }
        } else {
            guard let entry = workspaceMapSmartFilter(key, value) else {
                throw workspaceSmartUnsupported("the \(key) filter has no NotesCTL equivalent")
            }
            if entry.isRaw {
                throw workspaceSmartUnsupported("the \(key) filter has no NotesCTL equivalent")
            }
            parts.append(try workspaceSmartTerm(entry, context: context))
        }
    }
    if parts.isEmpty { return nil }
    return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " AND ") + ")"
}

/// Python truthiness of a JSON value, as the engine's `bool(value)` reads it.
private func workspaceSmartBool(_ value: Value) -> Bool {
    switch value {
    case .bool(let flag): return flag
    case .int(let number): return number != 0
    case .double(let number): return number != 0
    case .string(let text): return !text.isEmpty
    case .array(let items): return !items.isEmpty
    case .object(let fields): return !fields.isEmpty
    case .data(_, let data): return !data.isEmpty
    case .null: return false
    }
}

/// The engine store's smart-filter mapping for the shapes the stored query
/// takes (`_map_smart_filter`). Returns `nil` for a key it does not know.
private func workspaceMapSmartFilter(_ key: String, _ value: Value) -> WorkspaceSmartEntry? {
    switch key {
    case "checklist":
        return WorkspaceSmartEntry(type: "checklist", value: .bool(workspaceSmartBool(value)))
    case "checklistInProgress":
        return WorkspaceSmartEntry(type: "checklistInProgress", value: .bool(workspaceSmartBool(value)))
    case "checklistCompleted":
        return WorkspaceSmartEntry(type: "checklistCompleted", value: .bool(workspaceSmartBool(value)))
    case "attachment":
        return WorkspaceSmartEntry(type: "attachment", value: .bool(workspaceSmartBool(value)))
    case "attachmentSection":
        guard let section = workspaceSmartInt(value) else {
            return WorkspaceSmartEntry(type: "attachmentSection", value: value, isRaw: true)
        }
        let names = [1: "Photo&Video", 2: "Drawing", 3: "Map", 4: "Website", 5: "Audio", 6: "Document", 7: "Scan"]
        return WorkspaceSmartEntry(
            type: "attachmentSection",
            value: .int(section),
            name: names[section] ?? "section\(section)"
        )
    case "pinned":
        return WorkspaceSmartEntry(type: "pinned", value: .bool(workspaceSmartBool(value)))
    case "systemPaper":
        return WorkspaceSmartEntry(type: "quickNotes", value: .bool(workspaceSmartBool(value)))
    case "passwordProtected":
        return WorkspaceSmartEntry(type: "locked", value: .bool(workspaceSmartBool(value)))
    case "shared":
        return WorkspaceSmartEntry(type: "shared", value: .bool(workspaceSmartBool(value)))
    case "mention":
        return WorkspaceSmartEntry(type: "mention", value: .bool(workspaceSmartBool(value)))
    case "sharedParticipant":
        return WorkspaceSmartEntry(type: "sharedParticipant", value: .string(workspaceSmartText(value)))
    case "mentionParticipant":
        return WorkspaceSmartEntry(type: "mentionParticipant", value: .string(workspaceSmartText(value)))
    case "tagged":
        return WorkspaceSmartEntry(type: "tagged", value: .bool(workspaceSmartBool(value)))
    case "deleted":
        return WorkspaceSmartEntry(type: "deleted", value: .bool(workspaceSmartBool(value)))
    case "tag":
        // The standardized value stands in for the display name (see the
        // translator's note); the evaluator compares tags case-insensitively.
        let standardized = workspaceSmartText(value)
        return WorkspaceSmartEntry(type: "tag", value: .string(standardized), name: standardized)
    case "folder":
        // The name is resolved by the term step, which has the folder list.
        return WorkspaceSmartEntry(type: "folder", value: .string(workspaceSmartText(value)))
    case "creationDateRelativeRange", "modificationDateRelativeRange":
        // The stored object (its type, custom amount and unit) rides along
        // as the value, and the term step reads it back; a non-object value
        // is carried as stored, as the engine carries it.
        if let range = value.objectValue {
            if range["type"] != nil, workspaceSmartInt(range["type"] ?? .null) == nil {
                return WorkspaceSmartEntry(type: key, value: value, isRaw: true)
            }
            if (range["type"].flatMap(workspaceSmartInt) ?? 0) == 6,
                range["customAmount"].flatMap(workspaceSmartInt) == nil
                    || range["customUnit"].flatMap(workspaceSmartInt) == nil
            {
                return WorkspaceSmartEntry(type: key, value: value, isRaw: true)
            }
        }
        return WorkspaceSmartEntry(type: key, value: value)
    case "creationDateRange", "modificationDateRange":
        // fromDate/toDate are read from the value object by the term step.
        return WorkspaceSmartEntry(type: key, value: value)
    default:
        return nil
    }
}

private func workspaceSmartInt(_ value: Value) -> Int? {
    switch value {
    case .int(let number): return number
    case .double(let number) where number.isFinite && number.rounded() == number:
        // A stored query can carry a magnitude Int cannot hold; Int(number)
        // would trap, so out-of-range reads as absent.
        return Int(exactly: number)
    default: return nil
    }
}

private func workspaceSmartText(_ value: Value) -> String {
    switch value {
    case .string(let text): return text
    case .int(let number): return String(number)
    case .double(let number): return String(number)
    case .bool(let flag): return flag ? "True" : "False"
    default: return ""
    }
}

/// Filter kinds the store maps but the Boolean term step refuses, as the
/// engine refuses them.
private let workspaceSmartRejectedKinds: Set<String> = [
    "mention", "sharedParticipant", "mentionParticipant", "tagged", "deleted",
]
private let workspaceSmartFacets: [String: String] = [
    "checklist": "has:checklist",
    "checklistInProgress": "checklist:open",
    "checklistCompleted": "checklist:done",
    "attachment": "has:attachment",
]
private let workspaceSmartFlags: [String: String] = [
    "pinned": "pinned", "quickNotes": "quicknote", "locked": "locked", "shared": "shared",
]
private let workspaceSmartSections: [Int: String] = [
    1: "(has:image OR has:video)",
    2: "has:drawing",
    3: "has:map",
    4: "has:url",
    5: "has:audio",
    7: "has:scan",
]

private func workspaceSmartTerm(_ entry: WorkspaceSmartEntry, context: WorkspaceSmartContext) throws -> String {
    let kind = entry.type
    if let facet = workspaceSmartFacets[kind] {
        return entry.value?.boolValue == true ? facet : "(NOT \(facet))"
    }
    if let flag = workspaceSmartFlags[kind] {
        return "\(flag):\(entry.value?.boolValue == true ? "true" : "false")"
    }
    if workspaceSmartRejectedKinds.contains(kind) {
        throw workspaceSmartUnsupported("the \(kind) filter has no NotesCTL equivalent")
    }
    switch kind {
    case "tag":
        let name = entry.name ?? entry.value?.stringValue ?? ""
        guard !name.isEmpty, !name.contains("\"") else {
            throw workspaceSmartUnsupported("a tag filter names a tag NotesCTL cannot quote")
        }
        return "tag:\"\(name)\""
    case "folder":
        let identifier = entry.value?.stringValue ?? ""
        let name = context.folderNamesByIdentifier[identifier]
        guard let name, !name.isEmpty, !name.contains("\""),
            context.folderNames.filter({ $0.caseInsensitiveCompare(name) == .orderedSame }).count == 1
        else {
            throw workspaceSmartUnsupported("a folder filter names a folder NotesCTL cannot match by name alone")
        }
        return "folder:\"\(name)\""
    case "attachmentSection":
        guard let section = entry.value.flatMap(workspaceSmartInt),
            let query = workspaceSmartSections[section]
        else {
            throw workspaceSmartUnsupported(
                "the \(entry.name ?? "attachment") section has no NotesCTL facet"
            )
        }
        return query
    case "creationDateRelativeRange", "modificationDateRelativeRange":
        let field = kind.hasPrefix("creation") ? "created" : "modified"
        return try workspaceSmartRelativeTerm(field: field, entry: entry, context: context)
    case "creationDateRange", "modificationDateRange":
        let field = kind.hasPrefix("creation") ? "created" : "modified"
        guard let range = entry.value?.objectValue else {
            throw workspaceSmartUnsupported("a date range has no bounds")
        }
        var bounds: [String] = []
        for (key, op) in [("fromDate", ">="), ("toDate", "<=")] {
            guard let raw = range[key], let day = workspaceSmartAppleDay(raw) else { continue }
            bounds.append("\(field):\(op)\(day)")
        }
        guard !bounds.isEmpty else { throw workspaceSmartUnsupported("a date range has no bounds") }
        return bounds.count == 1 ? bounds[0] : "(" + bounds.joined(separator: " AND ") + ")"
    default:
        throw workspaceSmartUnsupported("the \(kind) filter has no NotesCTL equivalent")
    }
}

/// The local `YYYY-MM-DD` an Apple-seconds stored date names, or `nil`.
private func workspaceSmartAppleDay(_ value: Value) -> String? {
    let seconds: Double?
    switch value {
    case .double(let number): seconds = number
    case .int(let number): seconds = Double(number)
    default: seconds = nil
    }
    guard let seconds, seconds.isFinite else { return nil }
    let date = Date(timeIntervalSinceReferenceDate: seconds)
    return workspaceDayString(date)
}

func workspaceDayString(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
}

/// Months before a day, clamping the day to the target month's length, as
/// the engine's `_months_before` does.
func workspaceMonthsBefore(_ day: Date, months: Int) -> Date {
    let calendar = Calendar.current
    let parts = calendar.dateComponents([.year, .month, .day], from: day)
    let index = (parts.year ?? 0) * 12 + (parts.month ?? 1) - 1 - months
    let targetYear = index >= 0 ? index / 12 : (index - 11) / 12
    let targetMonth = index - targetYear * 12 + 1
    guard let first = calendar.date(from: DateComponents(year: targetYear, month: targetMonth, day: 1)),
        let days = calendar.range(of: .day, in: .month, for: first)
    else { return day }
    let clamped = min(parts.day ?? 1, days.count)
    return calendar.date(from: DateComponents(year: targetYear, month: targetMonth, day: clamped)) ?? day
}

private func workspaceSmartRelativeTerm(
    field: String,
    entry: WorkspaceSmartEntry,
    context: WorkspaceSmartContext
) throws -> String {
    let today = context.today
    // A stored object entry is read back as stored; anything else carries
    // its range name as a string.
    if let range = entry.value?.objectValue {
        return try workspaceSmartRelativeObjectTerm(field: field, range: range, context: context)
    }
    let name = entry.value?.stringValue ?? ""
    if name == "today" { return "\(field):\(workspaceDayString(today))" }
    if name == "yesterday" {
        let day = Calendar.current.date(byAdding: .day, value: -1, to: today) ?? today
        return "\(field):\(workspaceDayString(day))"
    }
    let fixed: [String: (unit: String, amount: Int)] = [
        "last7Days": ("days", 7),
        "last30Days": ("days", 30),
        "last3Months": ("months", 3),
        "last12Months": ("months", 12),
    ]
    guard let (unit, amount) = fixed[name] else {
        throw workspaceSmartUnsupported("a relative date range is unknown")
    }
    let start: Date
    if unit == "days" {
        start = Calendar.current.date(byAdding: .day, value: -amount, to: today) ?? today
    } else {
        start = workspaceMonthsBefore(today, months: amount)
    }
    return "\(field):>=\(workspaceDayString(start))"
}

private func workspaceSmartRelativeObjectTerm(
    field: String,
    range: [String: Value],
    context: WorkspaceSmartContext
) throws -> String {
    let today = context.today
    // A missing type reads as 0, as the engine's `value.get("type", 0)` does;
    // a present non-integer type was already refused as raw by the mapping.
    let rangeType = range["type"].flatMap(workspaceSmartInt) ?? 0
    let names = [0: "today", 1: "yesterday", 2: "last7Days", 3: "last30Days", 4: "last3Months", 5: "last12Months"]
    if rangeType != 6 {
        let named = WorkspaceSmartEntry(type: "relative", value: .string(names[rangeType] ?? "type\(rangeType)"))
        return try workspaceSmartRelativeTerm(field: field, entry: named, context: context)
    }
    guard let rawAmount = range["customAmount"].flatMap(workspaceSmartInt),
        let rawUnit = range["customUnit"].flatMap(workspaceSmartInt)
    else {
        throw workspaceSmartUnsupported("a relative date range is unknown")
    }
    var unit: String
    var amount = rawAmount
    switch rawUnit {
    case 0: unit = "hours"
    case 1: unit = "days"
    case 2: unit = "days"; amount = rawAmount * 7
    case 3: unit = "months"
    case 4: unit = "months"; amount = rawAmount * 12
    default: unit = "unit\(rawUnit)"
    }
    guard unit == "days" || unit == "months", (0 ... 100_000).contains(amount) else {
        throw workspaceSmartUnsupported("a relative date uses hours or an unknown unit")
    }
    let start: Date
    if unit == "days" {
        guard let day = Calendar.current.date(byAdding: .day, value: -amount, to: today) else {
            throw workspaceSmartUnsupported("a relative date range is out of range")
        }
        start = day
    } else {
        start = workspaceMonthsBefore(today, months: amount)
    }
    return "\(field):>=\(workspaceDayString(start))"
}

// MARK: - Candidates: one note's metadata for workspace answers

/// One note's metadata for a workspace answer, with what its contents add
/// when they were read (`hasChecklist`, counts, tags, the evaluated view).
/// `nil` traits mean the contents were not read or could not be read, which
/// the counts and views treat as not matching, never as an empty note.
struct WorkspaceCandidate: Sendable {
    var identifier: String
    /// The database row key, as a scripting id carries it (`…/pN`).
    var pk: Int?
    var title = ""
    var snippet: String?
    var folderIdentifier: String?
    var folderID: Int?
    var folderName: String?
    var accountName: String?
    var created: Date?
    var modified: Date?
    var isPinned = false
    var isLocked = false
    var isRecentlyDeleted = false
    var isShared = false
    var isQuick = false
    var hasChecklist: Bool?
    var hasAttachment: Bool?
    var attachmentCount: Int?
    var checklistDone: Int?
    var checklistTotal: Int?
    var bodyPreview: String?
    /// Tag names without the leading `#`, as the engine lists them.
    var tags: [String] = []
    /// The lead visual's attachment identifier, when one has a file here.
    var thumb: String?
    /// Whether the note's contents were read (locked notes are not known).
    var bodyKnown = true
    /// The note as a Boolean query reads it, for search and smart views.
    var view: BooleanNoteView?
}

/// The pointer a workspace result carries for a note's row key: the `pN` of
/// its scripting id. TopoText keeps a note's row key internal, but the
/// scripting id it reports embeds it, and the mapper supplies that id.
func workspacePrimaryKey(inScriptID scriptID: String) -> Int? {
    NotesScriptID(scriptID).map { Int($0.primaryKey) }
}

/// The scripting id for a row key, when the store's UUID is known (from any
/// scripting id the mapper reports).
func workspaceScriptID(storeUUID: String, kind: NotesIDKind, primaryKey: Int) -> String {
    NotesScriptID(storeUUID: storeUUID, kind: kind, primaryKey: Int64(primaryKey)).description
}

/// The title a workspace row shows, and where it came from: the note's
/// title, else its preview's first line, else "Untitled".
func workspaceDisplayTitle(title: String, snippet: String?) -> (title: String, source: String) {
    if !title.isEmpty { return (title, "title") }
    if let snippet {
        let first = snippet.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init)
            .flatMap { $0.isEmpty ? nil : $0 }
        if let first { return (first, "snippet") }
    }
    return ("Untitled", "missing")
}

/// A collapsed preview like the engine's: whitespace joined, cut at 180
/// characters with an ellipsis.
func workspacePreview(_ text: String) -> String {
    let cleaned = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard cleaned.count > 180 else { return cleaned }
    return String(cleaned.prefix(180)) + "..."
}

// MARK: - Bootstrap counts and activity

/// The sidebar counts over candidate metadata, as the engine counts them:
/// active notes (not in Recently Deleted) for `all`, plus pinned, today's
/// and this week's modifications, checklists, and attachments (from read
/// contents; `nil` traits count as absent), locked, and shared; deleted and
/// quick notes counted over every candidate, as the engine counts quick
/// notes over the active-plus-quick scope.
func workspaceCounts(candidates: [WorkspaceCandidate], today: Date) -> [String: Value] {
    let calendar = Calendar.current
    let todayStart = calendar.startOfDay(for: today)
    let weekStart = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
    var counts = [String: Int](
        uniqueKeysWithValues: [
            "all", "pinned", "today", "week", "checklists", "attachments", "locked", "deleted", "quick", "shared",
        ].map { ($0, 0) }
    )
    for candidate in candidates {
        if candidate.isRecentlyDeleted {
            counts["deleted"] = (counts["deleted"] ?? 0) + 1
            continue
        }
        counts["all"] = (counts["all"] ?? 0) + 1
        if candidate.isPinned { counts["pinned"] = (counts["pinned"] ?? 0) + 1 }
        if let modified = candidate.modified {
            if modified >= todayStart { counts["today"] = (counts["today"] ?? 0) + 1 }
            if modified >= weekStart { counts["week"] = (counts["week"] ?? 0) + 1 }
        }
        if candidate.hasChecklist == true { counts["checklists"] = (counts["checklists"] ?? 0) + 1 }
        if candidate.hasAttachment == true { counts["attachments"] = (counts["attachments"] ?? 0) + 1 }
        if candidate.isLocked { counts["locked"] = (counts["locked"] ?? 0) + 1 }
        if candidate.isShared { counts["shared"] = (counts["shared"] ?? 0) + 1 }
        if candidate.isQuick { counts["quick"] = (counts["quick"] ?? 0) + 1 }
    }
    return counts.mapValues { .int($0) }
}

/// Per-day created and last-modified counts for the 53 weeks ending today,
/// from the Monday of the first week, as the engine's activity grid counts
/// them. Dates outside the grid are left out.
func workspaceActivity(
    dates: [(created: Date?, modified: Date?)],
    today: Date,
    calendar: Calendar = .current
) -> (start: Date, end: Date, created: [Int], modified: [Int]) {
    let end = calendar.startOfDay(for: today)
    let weekday = calendar.component(.weekday, from: end)  // Sunday is 1.
    let daysSinceMonday = (weekday + 5) % 7
    let firstMonday = calendar.date(byAdding: .day, value: -daysSinceMonday, to: end) ?? end
    let start = calendar.date(byAdding: .day, value: -52 * 7, to: firstMonday) ?? firstMonday
    let days = Int((end.timeIntervalSince(start) / 86_400).rounded(.down)) + 1
    var created = Array(repeating: 0, count: max(0, days))
    var modified = Array(repeating: 0, count: max(0, days))
    func bucket(_ date: Date?) -> Int? {
        guard let date else { return nil }
        let day = calendar.startOfDay(for: date)
        let index = Int((day.timeIntervalSince(start) / 86_400).rounded(.down))
        guard created.indices.contains(index) else { return nil }
        return index
    }
    for entry in dates {
        if let index = bucket(entry.created) { created[index] += 1 }
        if let index = bucket(entry.modified) { modified[index] += 1 }
    }
    return (start, end, created, modified)
}

// MARK: - Mentions

/// One note a mentions search can name.
struct WorkspaceMentionNote: Sendable {
    var identifier: String
    var title: String
    var snippet: String?
    var folderName: String?
}

/// One folder a mentions search can name (`folder` or `smartFolder`).
struct WorkspaceMentionFolder: Sendable {
    var identifier: String
    var name: String
    var kind: String
}

private func workspaceFold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
}

/// The `@`-picker items for a query: notes whose title starts with the
/// folded query first, then notes whose title contains it, each bucket in
/// the order given (newest first), 20 notes and 8 folders at most. A note's
/// title falls back to its preview's first line, then "Untitled".
func workspaceMentionItems(
    notes: [WorkspaceMentionNote],
    folders: [WorkspaceMentionFolder],
    query: String
) -> [Value] {
    let needle = workspaceFold(query.trimmingCharacters(in: .whitespacesAndNewlines))
    var prefix: [Value] = []
    var contains: [Value] = []
    for note in notes {
        guard !note.identifier.isEmpty else { continue }
        let title = workspaceDisplayTitle(title: note.title, snippet: note.snippet).title
        let folded = workspaceFold(title)
        if !needle.isEmpty, !folded.contains(needle) { continue }
        let item: [String: Value] = [
            "type": .string("resource_link"),
            "uri": .string("notesctl://note/\(note.identifier)"),
            "name": .string(title),
            "mimeType": .string("application/json"),
            "description": .string(note.folderName ?? "Notes"),
        ]
        if folded.hasPrefix(needle) {
            if prefix.count < 20 { prefix.append(.object(item)) }
        } else if contains.count < 20 {
            contains.append(.object(item))
        }
        if prefix.count >= 20 { break }
    }
    var folderItems: [Value] = []
    for folder in folders where folder.kind == "folder" || folder.kind == "smartFolder" {
        guard !folder.identifier.isEmpty else { continue }
        if !needle.isEmpty, !workspaceFold(folder.name).contains(needle) { continue }
        folderItems.append(
            .object([
                "type": .string("resource_link"),
                "uri": .string("notesctl://folder/\(folder.identifier)"),
                "name": .string(folder.name),
                "mimeType": .string("application/json"),
                "description": .string(folder.kind == "smartFolder" ? "Smart folder" : "Notes folder"),
            ])
        )
        if folderItems.count >= 8 { break }
    }
    return Array((prefix + contains).prefix(20)) + folderItems
}

// MARK: - List views: sorting, cursors, paging

/// The workspace list views, in the engine's order.
let workspaceListViews: [String] = [
    "all", "pinned", "today", "week", "checklists", "attachments", "folder", "smart", "tag", "search", "day",
    "deleted", "quick", "locked", "shared",
]

/// A list position: after a (sort key, row key) pair, or after `offset`
/// title-sorted rows, as the engine's cursor encodes it.
struct WorkspaceListPosition: Equatable, Sendable {
    var key: Double?
    var pk: Int?
    var offset = 0
}

/// The engine's cursor for a position: `v1:m:<hex>:<pk>` for modified,
/// `v1:c:…` for created, `v1:t:<offset>` for title.
func workspaceListCursorString(sort: String, key: Double?, pk: Int?, offset: Int) -> String {
    if sort == "title" { return "v1:t:\(offset)" }
    let marker = sort == "created" ? "c" : "m"
    return "v1:\(marker):\(hexFloatString(key ?? 0)):\(pk ?? 0)"
}

/// Parses a cursor for a sort, or `nil` when it doesn't belong to it (the
/// caller refuses it as the engine does).
func parseWorkspaceListCursor(_ cursor: String, sort: String) -> WorkspaceListPosition? {
    let parts = cursor.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    if sort == "title" {
        guard parts.count == 3, parts[0] == "v1", parts[1] == "t",
            let offset = Int(parts[2]), (0 ... 10_000_000).contains(offset)
        else { return nil }
        return WorkspaceListPosition(offset: offset)
    }
    let marker = sort == "created" ? "c" : "m"
    guard parts.count == 4, parts[0] == "v1", parts[1] == marker,
        let key = parseHexFloat(parts[2]), key.isFinite,
        let pk = Int(parts[3]), pk >= 0
    else { return nil }
    return WorkspaceListPosition(key: key, pk: pk)
}

private func workspaceSortKey(_ candidate: WorkspaceCandidate, sort: String) -> Double {
    let date = sort == "created" ? candidate.created : candidate.modified
    return date?.timeIntervalSinceReferenceDate ?? 0
}

/// Candidates in workspace list order: modified or created newest first
/// (row key descending as the tiebreak, identifier when the key is
/// unknown), or title A to Z case-insensitively.
func workspaceSortedCandidates(_ candidates: [WorkspaceCandidate], sort: String) -> [WorkspaceCandidate] {
    if sort == "title" {
        return candidates.sorted { left, right in
            let a = workspaceDisplayTitle(title: left.title, snippet: left.snippet).title.lowercased()
            let b = workspaceDisplayTitle(title: right.title, snippet: right.snippet).title.lowercased()
            if a != b { return a < b }
            return left.identifier < right.identifier
        }
    }
    return candidates.sorted { left, right in
        let a = workspaceSortKey(left, sort: sort)
        let b = workspaceSortKey(right, sort: sort)
        if a != b { return a > b }
        let ap = left.pk ?? 0
        let bp = right.pk ?? 0
        if ap != bp { return ap > bp }
        return left.identifier > right.identifier
    }
}

/// Whether a candidate starts strictly after a date-sorted position.
private func workspaceIsAfter(
    _ candidate: WorkspaceCandidate,
    sort: String,
    position: WorkspaceListPosition
) -> Bool {
    guard let key = position.key else { return true }
    let value = workspaceSortKey(candidate, sort: sort)
    if value != key { return value < key }
    return (candidate.pk ?? 0) < (position.pk ?? 0)
}

/// One page of a plain (non-query) view: the rows after the cursor, and the
/// next cursor when more remain.
func workspaceListPage(
    sorted: [WorkspaceCandidate],
    sort: String,
    cursor: String?,
    limit: Int
) throws -> (items: [WorkspaceCandidate], nextCursor: String?) {
    let position: WorkspaceListPosition
    let startIndex: Int
    if let cursor {
        guard let parsed = parseWorkspaceListCursor(cursor, sort: sort) else {
            throw WorkspaceQueryError(
                code: "invalid_cursor",
                message: "cursor does not belong to this view and sort; start again without a cursor"
            )
        }
        position = parsed
        if sort == "title" {
            startIndex = min(parsed.offset, sorted.count)
        } else {
            startIndex = sorted.firstIndex { workspaceIsAfter($0, sort: sort, position: parsed) } ?? sorted.count
        }
    } else {
        position = WorkspaceListPosition()
        startIndex = 0
    }
    let items = Array(sorted.dropFirst(startIndex).prefix(max(0, limit)))
    guard items.count == limit, limit > 0 else { return (items, nil) }
    let consumedIndex = startIndex + items.count - 1
    guard consumedIndex + 1 < sorted.count else { return (items, nil) }
    let last = items[items.count - 1]
    let next = workspaceListCursorString(
        sort: sort,
        key: workspaceSortKey(last, sort: sort),
        pk: last.pk,
        offset: startIndex + items.count
    )
    _ = position
    return (items, next)
}

/// The coverage of one query-evaluated page, worded as the engine words it.
func workspaceQueryCoverage(
    candidateCount: Int,
    scanned: Int,
    unexamined: Int,
    returned: Int,
    scanLimit: Int,
    resultLimit: Int,
    scanComplete: Bool,
    stopReason: String,
    bodyUnavailable: Int,
    sort: String
) -> [String: Value] {
    [
        "candidateNotes": .int(candidateCount),
        "scannedNotes": .int(scanned),
        "unexaminedNotes": .int(unexamined),
        "returnedNotes": .int(returned),
        "scanLimit": .int(scanLimit),
        "resultLimit": .int(resultLimit),
        "scanComplete": .bool(scanComplete),
        "stopReason": .string(stopReason),
        "bodyUnavailableNotes": .int(bodyUnavailable),
        "scope": .string("active-local-notes"),
        "order": .string(sort == "title" ? "title-ascending" : "\(sort)-descending"),
    ]
}

/// One page of a Boolean-query view (smart, tag, search): candidates in
/// sort order are evaluated from the cursor until the page fills (one
/// lookahead match), the scan budget runs out, or they run out, as the
/// engine's search paging does. The cursor names the scan position either
/// way, so a scan-limited page resumes where it stopped.
func workspaceQueryPage(
    sorted: [WorkspaceCandidate],
    query: BooleanNoteQuery,
    sort: String,
    cursor: String?,
    limit: Int,
    scanLimit: Int
) throws -> (items: [WorkspaceCandidate], nextCursor: String?, coverage: [String: Value]) {
    var startIndex = 0
    if let cursor {
        guard let parsed = parseWorkspaceListCursor(cursor, sort: sort) else {
            throw WorkspaceQueryError(
                code: "invalid_cursor",
                message: "cursor does not belong to this view and sort; start again without a cursor"
            )
        }
        if sort == "title" {
            startIndex = min(parsed.offset, sorted.count)
        } else {
            startIndex = sorted.firstIndex { workspaceIsAfter($0, sort: sort, position: parsed) } ?? sorted.count
        }
    }
    var matches: [(candidate: WorkspaceCandidate, index: Int)] = []
    var scanned = 0
    var unavailable = 0
    var lastScannedIndex: Int?
    var exhausted = false
    var index = startIndex
    while index < sorted.count, scanned < scanLimit, matches.count <= limit {
        let candidate = sorted[index]
        scanned += 1
        lastScannedIndex = index
        if !candidate.bodyKnown { unavailable += 1 }
        if let view = candidate.view, query.evaluate(view: view) {
            matches.append((candidate, index))
        }
        index += 1
    }
    if index >= sorted.count { exhausted = true }
    let stopReason: String
    let nextCursor: String?
    let unexamined: Int
    if matches.count > limit {
        stopReason = "result_limit"
        let anchor = matches[max(0, limit - 1)]
        nextCursor = workspaceListCursorString(
            sort: sort,
            key: workspaceSortKey(anchor.candidate, sort: sort),
            pk: anchor.candidate.pk,
            offset: anchor.index + 1
        )
        unexamined = max(0, sorted.count - anchor.index - 1)
    } else if exhausted {
        stopReason = "complete"
        nextCursor = nil
        unexamined = 0
    } else {
        stopReason = "scan_limit"
        if sort == "title" {
            let offset = (lastScannedIndex ?? startIndex - 1) + 1
            nextCursor = workspaceListCursorString(sort: sort, key: nil, pk: nil, offset: offset)
            unexamined = max(0, sorted.count - offset)
        } else if let lastIndex = lastScannedIndex {
            let last = sorted[lastIndex]
            nextCursor = workspaceListCursorString(
                sort: sort,
                key: workspaceSortKey(last, sort: sort),
                pk: last.pk,
                offset: lastIndex + 1
            )
            unexamined = max(0, sorted.count - lastIndex - 1)
        } else {
            nextCursor = nil
            unexamined = max(0, sorted.count - startIndex)
        }
    }
    let coverage = workspaceQueryCoverage(
        candidateCount: sorted.count,
        scanned: scanned,
        unexamined: unexamined,
        returned: min(matches.count, limit),
        scanLimit: scanLimit,
        resultLimit: limit,
        scanComplete: nextCursor == nil,
        stopReason: stopReason,
        bodyUnavailable: unavailable,
        sort: sort
    )
    return (matches.prefix(max(0, limit)).map(\.candidate), nextCursor, coverage)
}

/// The folders that are shared, from the folders shared notes sit in and
/// their ancestors: a folder holding a shared note, and every folder above
/// it, is shared. Empty shared folders are not seen this way.
func workspaceSharedFolderIDs(
    folders: [(id: String, parentID: String?)],
    sharedNoteFolderIDs: Set<String>
) -> Set<String> {
    let parents: [String: String?] = Dictionary(
        folders.map { ($0.id, $0.parentID) },
        uniquingKeysWith: { first, _ in first }
    )
    var shared = sharedNoteFolderIDs
    for folderID in sharedNoteFolderIDs {
        var visited: Set<String> = [folderID]
        var parent: String? = parents[folderID] ?? nil
        while let id = parent, visited.insert(id).inserted {
            shared.insert(id)
            parent = parents[id] ?? nil
        }
    }
    return shared
}

// MARK: - List items

/// One workspace list row, shaped as the engine shapes its rows where the
/// native metadata carries the same facts: row key, identifier, title and
/// its source (the stored title, else the preview's first line), folder and
/// account names with their identifiers, dates with the engine checkpoint,
/// pinned/checklist/attachment facts, tags, the lead visual's identifier
/// (`thumb`, null when none has a file here), and checklist progress.
func workspaceListItem(_ candidate: WorkspaceCandidate, deleted: Bool = false) -> Value {
    let display = workspaceDisplayTitle(title: candidate.title, snippet: candidate.snippet)
    var object: [String: Value] = [:]
    if let pk = candidate.pk { object["id"] = .int(pk) }
    object["identifier"] = .string(candidate.identifier)
    object["title"] = .string(display.title)
    object["titleSource"] = .string(display.source)
    if let folderID = candidate.folderID {
        object["folderId"] = .int(folderID)
    } else {
        object["folderId"] = .null
    }
    object["folder"] = candidate.folderName.map { .string($0) } ?? .null
    object["folderIdentifier"] = candidate.folderIdentifier.map { .string($0) } ?? .null
    object["account"] = .string(candidate.accountName ?? "iCloud")
    object["created"] = candidate.created.map { .string($0.formatted(.iso8601)) } ?? .null
    object["modified"] = candidate.modified.map { .string($0.formatted(.iso8601)) } ?? .null
    object["modifiedCheckpoint"] = appleCheckpointToken(for: candidate.modified).map { .string($0) } ?? .null
    object["pinned"] = .bool(candidate.isPinned)
    object["hasChecklist"] = .bool(candidate.hasChecklist ?? false)
    if let attachmentCount = candidate.attachmentCount {
        object["attachmentCount"] = .int(attachmentCount)
    }
    object["isLocked"] = .bool(candidate.isLocked)
    object["isShared"] = .bool(candidate.isShared)
    object["isSystemPaper"] = .bool(candidate.isQuick)
    object["deepLink"] = .string("applenotes://showNote?identifier=\(candidate.identifier)")
    let previewText = candidate.bodyPreview ?? candidate.snippet ?? ""
    object["bodyPreview"] = .string(workspacePreview(previewText))
    object["textDecoded"] = .bool(candidate.bodyKnown && candidate.bodyPreview != nil)
    object["tags"] = .array(candidate.tags.map { .string($0) })
    object["thumb"] = candidate.thumb.map { .string($0) } ?? .null
    if candidate.hasChecklist == true, let total = candidate.checklistTotal, total > 0 {
        object["checklist"] = .object([
            "done": .int(candidate.checklistDone ?? 0),
            "total": .int(total),
        ])
    }
    if deleted { object["deleted"] = true }
    return .object(object)
}

// MARK: - Detail pieces

/// The outline of a block list: title, heading, and subheading blocks at
/// levels 1 to 3, with their index in the block list.
func workspaceOutline(blocks: [Value]) -> [Value] {
    let levels = ["title": 1, "heading": 2, "subheading": 3]
    var outline: [Value] = []
    for (index, block) in blocks.enumerated() {
        guard let object = block.objectValue, let style = object["style"]?.stringValue,
            let level = levels[style]
        else { continue }
        let text = object["text"]?.stringValue ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
        outline.append(
            .object([
                "level": .int(level),
                "text": .string(text),
                "blockIndex": .int(index),
            ])
        )
    }
    return outline
}

/// A note's checklist items as the engine numbers them: every checklist
/// paragraph in body order takes the next index (empty ones included), and
/// `blockIndex` points at its block in the block list.
func workspaceChecklistItems(blocks: [Value]) -> [Value] {
    var items: [Value] = []
    for (position, block) in blocks.enumerated() {
        guard let object = block.objectValue, object["style"]?.stringValue == "checklist" else { continue }
        items.append(
            .object([
                "index": .int(items.count),
                "text": .string(object["text"]?.stringValue ?? ""),
                "checked": .bool(object["checked"]?.boolValue ?? false),
                "blockIndex": .int(position),
            ])
        )
    }
    return items
}

// MARK: - Images

/// The most attachment identifiers one images answer takes.
let workspaceMaxImageIdentifiers = 24
/// The base64 budget of one images answer, in characters.
let workspaceImageResponseBudget = 6 * 1024 * 1024
/// The largest original file one images answer reads for a large preview.
let workspaceMaxImageFileBytes = 8 * 1024 * 1024
/// The web-displayable image types an images answer returns as-is.
let workspaceWebImageTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

/// Identifiers trimmed, de-duplicated (first occurrence kept), 1 to
/// `maximum` of them, as the engine's identifier list reads.
func workspaceIdentifierList(_ identifiers: [String], maximum: Int) -> [String] {
    var result: [String] = []
    for raw in identifiers {
        let identifier = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, identifier.count <= 128, !result.contains(identifier) else { continue }
        result.append(identifier)
    }
    return Array(result.prefix(maximum))
}

/// What the workspace does with one attachment's file: return it as it is,
/// scale it down to a thumbnail edge, or leave it out with a reason.
enum WorkspaceImageDecision: Equatable, Sendable {
    case passthrough
    case downscale(maxDimension: Int)
    case omit(reason: String)
}

/// The decision for one file, as the engine chooses between a preview and
/// an original: a large answer takes a web image of at most 8 MiB as it is;
/// a small answer scales whatever fits the scaled-read cap (25 MiB) down to
/// a 512-pixel edge, because the native file is the attachment's own file,
/// not a rendered preview.
func workspaceImageDecision(fileBytes: Int?, mimeType: String?, size: String) -> WorkspaceImageDecision {
    guard let fileBytes else { return .omit(reason: "not_found") }
    if size == "large" {
        if fileBytes <= workspaceMaxImageFileBytes {
            guard let mimeType, workspaceWebImageTypes.contains(mimeType) else {
                return .omit(reason: "not_image")
            }
            return .passthrough
        }
        guard fileBytes <= 25 * 1024 * 1024 else { return .omit(reason: "too_large") }
        return .downscale(maxDimension: 2048)
    }
    guard fileBytes <= 25 * 1024 * 1024 else { return .omit(reason: "too_large") }
    return .downscale(maxDimension: 512)
}

/// Which encoded images fit the response budget, in order: an image that
/// would pass the budget is omitted (and later, smaller ones still fit).
func workspaceImageBudget(
    encodedLengths: [(identifier: String, length: Int)],
    budget: Int = workspaceImageResponseBudget
) -> (included: [String], omitted: [String]) {
    var used = 0
    var included: [String] = []
    var omitted: [String] = []
    for entry in encodedLengths {
        if used + entry.length > budget {
            omitted.append(entry.identifier)
        } else {
            used += entry.length
            included.append(entry.identifier)
        }
    }
    return (included, omitted)
}
