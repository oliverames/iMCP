import CryptoKit
import Foundation

// Finding, reading, editing, moving, and removing notes and folders through the Notes app's
// scripting interface.
//
// This file holds the logic that needs no Notes app, so that tests can cover it:
// checking a request, the guard that refuses a stale write, reading the script's answers,
// and the fixed script. `NotesOrganizeTools.swift` connects it to the Notes service.

/// A note as the Notes app reports it, through scripting.
struct NotesScriptNote: Equatable, Sendable {
    /// The number of strings that the `getNote` handler returns for one note.
    static let fieldCount = 11

    let id: String
    let title: String
    let folderID: String
    let folder: String
    let account: String
    let created: Date?
    let modified: Date?
    let plainText: String
    let bodyHTML: String
    let isPasswordProtected: Bool
    let isShared: Bool
    let attachmentCount: Int

    /// The answer of `getNote`, which lists these fields in order and ends with the account name.
    init(fields: [String]) throws {
        guard fields.count == Self.fieldCount + 1 else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        id = fields[0]
        title = fields[1]
        folderID = fields[2]
        folder = fields[3]
        created = NotesDates.date(fromLocalISO: fields[4])
        modified = NotesDates.date(fromLocalISO: fields[5])
        plainText = fields[6]
        bodyHTML = fields[7]
        isPasswordProtected = fields[8] == "true"
        isShared = fields[9] == "true"
        attachmentCount = Int(fields[10]) ?? 0
        account = fields[11]
    }

    /// A short code of the note's text, which a later write passes back to show that the text is unchanged.
    var contentHash: String { NotesContentHash.hash(of: plainText) }
}

/// A line of a list of notes: the note, where it is, and when it changed.
struct NotesScriptSummary: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let title: String
    let folder: String
    let folderID: String
    let modified: Date?

    /// Reads a flat list of strings, `fieldCount` for each note.
    static func list(from fields: [String]) throws -> [NotesScriptSummary] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptSummary(
                id: fields[start],
                title: fields[start + 1],
                folder: fields[start + 2],
                folderID: fields[start + 3],
                modified: NotesDates.date(fromLocalISO: fields[start + 4])
            )
        }
    }

    /// The most recently changed first, at most `limit`, leaving out the notes that were deleted.
    static func recent(_ notes: [NotesScriptSummary], limit: Int) -> [NotesScriptSummary] {
        let kept = notes.filter { !NotesFolderNames.isRecentlyDeleted($0.folder) }
        let sorted = kept.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        return Array(sorted.prefix(max(0, limit)))
    }
}

/// A folder of the tree of folders.
struct NotesScriptFolder: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let name: String
    /// The id of the folder that holds this one, or empty at the top level of the account.
    let parentID: String
    let account: String
    let noteCount: Int

    static func list(from fields: [String]) throws -> [NotesScriptFolder] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptFolder(
                id: fields[start],
                name: fields[start + 1],
                parentID: fields[start + 2],
                account: fields[start + 3],
                noteCount: Int(fields[start + 4]) ?? 0
            )
        }
    }

    /// The folders as a tree, in the order that they were listed.
    static func tree(_ folders: [NotesScriptFolder]) -> [Node] {
        let ids = Set(folders.map(\.id))
        func children(of parent: String) -> [Node] {
            folders.filter { $0.parentID == parent }.map {
                Node(folder: $0, children: children(of: $0.id))
            }
        }
        // A folder whose parent isn't listed is shown at the top, so that none is lost.
        let top = folders.filter { $0.parentID.isEmpty || !ids.contains($0.parentID) }
        return top.map { Node(folder: $0, children: children(of: $0.id)) }
    }

    struct Node: Equatable, Sendable {
        let folder: NotesScriptFolder
        let children: [Node]
    }
}

/// An attachment of a note.
struct NotesScriptAttachment: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let name: String
    let contentID: String
    let url: String
    let created: Date?

    static func list(from fields: [String]) throws -> [NotesScriptAttachment] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptAttachment(
                id: fields[start],
                name: fields[start + 1],
                contentID: fields[start + 2],
                url: fields[start + 3],
                created: NotesDates.date(fromLocalISO: fields[start + 4])
            )
        }
    }
}

/// The names that the Notes app gives its own folders.
enum NotesFolderNames {
    /// Notes shows deleted notes in a folder with this name, in English.
    /// The scripting interface has no flag for it, so another language's name isn't recognized.
    static func isRecentlyDeleted(_ name: String) -> Bool {
        name == "Recently Deleted"
    }
}

/// The dates that scripting returns, as local ISO 8601 text without a time zone.
enum NotesDates {
    static func date(fromLocalISO text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: text)
    }

    static func iso(_ date: Date?) -> String? {
        date.map { $0.formatted(.iso8601) }
    }
}

/// A code of a note's text.
///
/// A write that changes or removes a note takes the code of the text that the caller read.
/// It is refused when the note has changed since, so that it never acts on a note the caller hasn't seen.
enum NotesContentHash {
    static func hash(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Throws unless `expected` is the code of `note`'s current text.
    static func requireCurrent(_ note: NotesScriptNote, expected: String) throws {
        let expected = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else {
            throw NotesWriteError.invalid(
                "expectedContentHash is required: read the note first and pass its contentHash"
            )
        }
        guard expected == note.contentHash else {
            throw NotesWriteError.stale
        }
    }

    /// The plain text that a delete must still find, once the caller's hash matches it.
    ///
    /// A note locked with a password has no readable text, so there is no hash to give for it, and
    /// the result is `nil`. A hash for a locked note is from before it was locked, so it is stale.
    static func requireCurrentForDelete(_ note: NotesScriptNote, expected: String?) throws -> String? {
        if note.isPasswordProtected {
            guard expected == nil else { throw NotesWriteError.stale }
            return nil
        }
        try requireCurrent(note, expected: expected ?? "")
        return note.plainText
    }
}

/// The arguments of the tools that organize and edit notes, once checked.
enum NotesOrganizeInput {
    static let maximumBatch = 50
    static let maximumListed = 200

    /// A note named by its database UUID or by the id that the scripting interface gives it,
    /// such as `x-coredata://…/ICNote/p12`.
    static func validatedNoteReference(_ id: String) throws -> NotesReference {
        try NotesReference.parse(id, label: "id", kind: .note)
    }

    static func validatedNoteReferences(_ ids: [String], maximum: Int = maximumBatch) throws -> [NotesReference] {
        guard !ids.isEmpty else { throw NotesWriteError.invalid("ids can't be empty") }
        guard ids.count <= maximum else {
            throw NotesWriteError.invalid("ids can have at most \(maximum) notes")
        }
        return try ids.map(validatedNoteReference)
    }

    /// A folder that must exist: its path can't be empty.
    static func requiredFolderPath(_ text: String) throws -> NotesFolderPath {
        try NotesFolderPath.parse(text)
    }

    /// Where a note moves to: a folder written as a path, or a folder's UUID or scripting id,
    /// which `notes_folders` reports.
    enum MoveTarget: Equatable, Sendable {
        case path(NotesFolderPath)
        case folder(NotesReference)
    }

    /// Reads a destination written as `Parent/Child`, a folder UUID, or an `x-coredata://` folder id.
    static func moveTarget(_ text: String) throws -> MoveTarget {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: trimmed) != nil || trimmed.hasPrefix(NotesScriptID.prefix) {
            return .folder(try NotesReference.parse(trimmed, label: "folder", kind: .folder))
        }
        return .path(try requiredFolderPath(text))
    }

    /// The path or the scripting id that the move script takes for `target`.
    static func resolvedMove(
        _ target: MoveTarget,
        account: String?,
        mapper: any NotesIDMapping,
        runner: any NotesScriptRunning
    ) async throws -> (path: NotesFolderPath, folderID: String?) {
        switch target {
        case .path(let path):
            return (try await NotesFolderResolver.resolvedPath(path, account: account, runner: runner), nil)
        case .folder(let reference):
            let resolved = try await mapper.resolve(reference, kind: .folder)
            return (NotesFolderPath(components: []), resolved.scriptID)
        }
    }

    static func validatedLimit(_ limit: Int?, default defaultLimit: Int) throws -> Int {
        guard let limit else { return defaultLimit }
        guard (1 ... maximumListed).contains(limit) else {
            throw NotesWriteError.invalid("limit must be between 1 and \(maximumListed)")
        }
        return limit
    }

    /// A file that an attachment is read from or written to: an absolute path with no control characters.
    static func validatedPath(_ path: String, called label: String) throws -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), path.count <= 1024,
            !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw NotesWriteError.invalid("\(label) must be an absolute path")
        }
        return path
    }
}

/// One saved search: a name for a Boolean query, as the Notes workspace keeps them.
struct NotesSavedSearch: Equatable, Sendable {
    let id: String
    var name: String
    var query: String
}

/// The saved searches, kept in one JSON file in iMCP's Application Support folder.
///
/// This is the Notes engine plugin's own store shape (`searches.json`: `{"items": [...]}`),
/// kept here rather than in Notes smart folders: a saved search is a named Boolean query for
/// the workspace, not a folder Notes collects notes into. Saving validates the query with the
/// same Boolean parser `notes_fetch`'s structuredQuery uses, refuses a 51st search, and a
/// damaged file reads as no searches, as the plugin's tolerant reader does.
final class NotesSavedSearchStore: @unchecked Sendable {
    /// The most saved searches kept at once.
    static let maximumCount = 50

    /// The file the saved searches are kept in, in iMCP's own Application Support folder.
    static var defaultFile: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP/NotesSavedSearches.json")
    }

    let file: URL
    private let lock = NSLock()

    init(file: URL = NotesSavedSearchStore.defaultFile) {
        self.file = file
    }

    /// The saved searches, oldest first. A missing or damaged file is no searches.
    func items() -> [NotesSavedSearch] {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    /// Saves a search, or updates the one `id` names, and returns every saved search.
    ///
    /// The name and query are trimmed; both must be non-empty, and the query must parse.
    /// A new search gets a fresh 16-character hex id. Saving a 51st, or updating an id that
    /// is gone, is refused.
    func save(id: String?, name: String, query: String) throws -> [NotesSavedSearch] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !query.isEmpty else {
            throw NotesWriteError.invalid("A saved search needs a name and a query")
        }
        do {
            _ = try parseBooleanNoteQuery(query)
        } catch let error as NotesSearchQueryError {
            throw NotesWriteError.invalid("invalid query: \(error.message)")
        }
        lock.lock()
        defer { lock.unlock() }
        var items = load()
        if let id {
            guard let index = items.firstIndex(where: { $0.id == id }) else {
                throw NotesWriteError.invalid("That saved search no longer exists")
            }
            items[index].name = name
            items[index].query = query
        } else {
            guard items.count < Self.maximumCount else {
                throw NotesWriteError.invalid("Keep at most \(Self.maximumCount) saved searches")
            }
            items.append(NotesSavedSearch(id: freshID(notIn: items), name: name, query: query))
        }
        try persist(items)
        return items
    }

    /// Deletes the saved search `id` names and returns what is left. An unknown id deletes
    /// nothing and is not an error, as the plugin's delete is.
    func delete(id: String) throws -> [NotesSavedSearch] {
        lock.lock()
        defer { lock.unlock() }
        let items = load().filter { $0.id != id }
        try persist(items)
        return items
    }

    private func freshID(notIn items: [NotesSavedSearch]) -> String {
        var candidate: String
        repeat {
            candidate = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        } while items.contains { $0.id == candidate }
        return candidate
    }

    /// The file's searches: entries that are not id/name/query strings are dropped, and at
    /// most the first `maximumCount` are kept. Anything unreadable is no searches.
    private func load() -> [NotesSavedSearch] {
        guard let data = try? Data(contentsOf: file),
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any],
            let entries = dictionary["items"] as? [[String: Any]]
        else { return [] }
        return entries.compactMap { entry in
            guard let id = entry["id"] as? String,
                let name = entry["name"] as? String,
                let query = entry["query"] as? String
            else { return nil }
            return NotesSavedSearch(id: id, name: name, query: query)
        }
        .prefix(Self.maximumCount)
        .map { $0 }
    }

    /// Rewrites the file with `items`, atomically, in a 0700 folder as a 0600 file.
    private func persist(_ items: [NotesSavedSearch]) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let entries: [[String: Any]] = items.map { ["id": $0.id, "name": $0.name, "query": $0.query] }
        let data = try JSONSerialization.data(withJSONObject: ["items": entries], options: [.sortedKeys])
        try data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// One saved Markdown export template's listing row, as the Notes engine's
/// `template list` reports it.
struct NotesTemplateSummary: Equatable, Sendable {
    let name: String
    let description: String
    let schemaVersion: Int?
    /// When the saved file was last modified, as UTC ISO 8601 text.
    let modified: String
}

/// What validation of a Markdown export template decided, ported from the Notes
/// engine's `template_schema.py` (schema version 1): the normalized template,
/// every rule filled in from the built-in standard template. Throws
/// `NotesWriteError.invalid` with the engine's `path: message` errors.
enum NotesTemplates {
    static let schemaVersion = 1
    static let standardName = "standard-markdown"
    static let maximumBytes = 256 * 1024
    static let maximumDepth = 64

    static let ruleIDs = [
        "document.header", "document.footer", "document.separator",
        "block.title", "block.heading", "block.subheading", "block.body",
        "block.bulleted", "block.dashed", "block.numbered",
        "block.checklist.checked", "block.checklist.unchecked", "block.code",
        "paragraph.quote",
        "inline.bold", "inline.italic", "inline.underline", "inline.strikethrough",
        "inline.link", "inline.superscript", "inline.subscript",
        "inline.highlight.purple", "inline.highlight.pink", "inline.highlight.orange",
        "inline.highlight.mint", "inline.highlight.blue", "inline.color",
        "attachment.image", "attachment.drawing.classic", "attachment.drawing.paper",
        "attachment.table", "attachment.audio", "attachment.video", "attachment.pdf",
        "attachment.scan", "attachment.map", "attachment.url.image", "attachment.url",
        "attachment.other",
    ]
    static let ruleModes: Set<String> = ["wrap", "linePrefix", "pattern", "plain", "omit"]
    static let ruleJoins: Set<String> = ["line", "paragraph"]
    static let assetModes: Set<String> = ["copy", "reference", "omit"]
    static let pathStyles: Set<String> = ["relative", "absolute"]
    static let inlineOrderValues = [
        "superscript", "subscript", "highlight", "strikethrough", "underline", "italic", "bold",
        "color", "link",
    ]
    static let placeholders: Set<String> = [
        "content", "title", "id", "uuid", "folder", "account", "created", "modified", "tags",
        "index", "checked", "url", "path", "alt", "caption", "filename", "kind", "uti", "color",
        "highlight", "exportStem",
    ]
    static let drawingRuleIDs: Set<String> = ["attachment.drawing.classic", "attachment.drawing.paper"]

    private static let topLevelKeys: Set<String> = [
        "schemaVersion", "name", "description", "extends", "assets", "inlineOrder", "rules",
        "options",
    ]
    private static let ruleKeys: Set<String> = ["mode", "before", "after", "value", "join", "format"]
    private static let assetKeys: Set<String> = ["mode", "pathStyle", "directory"]
    private static let optionKeys: Set<String> = ["titleFallback", "richLinkImages", "richLinkImageCaption"]
    private static let richLinkImageCaptions: Set<String> = ["none", "followingItalicParagraph"]
    private static let tokenPattern = try! NSRegularExpression(pattern: "\\{\\{\\s*([^{}]+?)\\s*\\}\\}")

    /// The built-in standard Markdown template, fully expanded, as the engine's
    /// `standard_template()` builds it.
    static func standardTemplate() -> [String: Any] {
        func wrap(_ before: String, _ after: String = "", join: String? = nil) -> [String: Any] {
            var rule: [String: Any] = ["mode": "wrap", "before": before, "after": after]
            if let join { rule["join"] = join }
            return rule
        }
        func pattern(_ value: String, join: String? = nil, format: String? = nil) -> [String: Any] {
            var rule: [String: Any] = ["mode": "pattern", "value": value]
            if let join { rule["join"] = join }
            if let format { rule["format"] = format }
            return rule
        }
        let rules: [String: Any] = [
            "document.header": pattern(""),
            "document.footer": pattern(""),
            "document.separator": pattern("\n\n---\n\n"),
            "block.title": wrap("# ", join: "paragraph"),
            "block.heading": wrap("## ", join: "paragraph"),
            "block.subheading": wrap("### ", join: "paragraph"),
            "block.body": ["mode": "plain", "join": "paragraph"],
            "block.bulleted": wrap("- ", join: "line"),
            "block.dashed": wrap("- ", join: "line"),
            "block.numbered": pattern("{{index}}. {{content}}", join: "line"),
            "block.checklist.checked": wrap("- [x] ", join: "line"),
            "block.checklist.unchecked": wrap("- [ ] ", join: "line"),
            "block.code": wrap("```\n", "\n```", join: "paragraph"),
            "paragraph.quote": ["mode": "linePrefix", "value": "> ", "join": "paragraph"],
            "inline.bold": wrap("**", "**"),
            "inline.italic": wrap("*", "*"),
            "inline.underline": wrap("<u>", "</u>"),
            "inline.strikethrough": wrap("~~", "~~"),
            "inline.link": pattern("[{{content}}]({{url}})"),
            "inline.superscript": wrap("<sup>", "</sup>"),
            "inline.subscript": wrap("<sub>", "</sub>"),
            "inline.highlight.purple": wrap("==", "=="),
            "inline.highlight.pink": wrap("==", "=="),
            "inline.highlight.orange": wrap("==", "=="),
            "inline.highlight.mint": wrap("==", "=="),
            "inline.highlight.blue": wrap("==", "=="),
            "inline.color": ["mode": "plain"],
            "attachment.image": pattern("![{{alt}}]({{path}})"),
            "attachment.drawing.classic": pattern("![{{alt}}]({{path}})", format: "svg"),
            "attachment.drawing.paper": pattern("![{{alt}}]({{path}})", format: "svg"),
            "attachment.table": ["mode": "plain", "join": "paragraph"],
            "attachment.audio": pattern("[{{alt}}]({{path}})"),
            "attachment.video": pattern("[{{alt}}]({{path}})"),
            "attachment.pdf": pattern("[{{alt}}]({{path}})"),
            "attachment.scan": pattern("![{{alt}}]({{path}})"),
            "attachment.map": pattern("[{{alt}}]({{url}})"),
            "attachment.url.image": pattern("![{{alt}}]({{url}})"),
            "attachment.url": pattern("[{{alt}}]({{url}})"),
            "attachment.other": pattern("[{{alt}}]({{path}})"),
        ]
        return [
            "schemaVersion": schemaVersion,
            "name": standardName,
            "description": "NotesCTL standard Markdown export",
            "extends": standardName,
            "assets": [
                "mode": "copy",
                "pathStyle": "relative",
                "directory": "{{exportStem}}.assets",
            ] as [String: Any],
            "inlineOrder": inlineOrderValues,
            "rules": rules,
            "options": [
                "titleFallback": true,
                "richLinkImages": false,
                "richLinkImageCaption": "none",
            ] as [String: Any],
        ]
    }

    /// Whether a value is a JSON boolean, not the number 0 or 1.
    static func isBoolean(_ value: Any) -> Bool {
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        return value is Bool
    }

    /// The errors of a template, and the normalized template when there are none:
    /// `extends: standard-markdown` templates may carry only overrides, and the
    /// result always holds every rule the renderer needs.
    static func validated(_ raw: Any) throws -> [String: Any] {
        var errors: [(path: String, message: String)] = []
        func fail(_ path: String, _ message: String) {
            errors.append((path, message))
        }
        if exceedsDepth(raw) {
            throw NotesWriteError.invalid(
                "invalid template: $: must not exceed \(maximumDepth) levels of JSON nesting"
            )
        }
        guard let template = raw as? [String: Any] else {
            throw NotesWriteError.invalid("invalid template: $: must be a JSON object")
        }
        for key in Set(template.keys).subtracting(topLevelKeys).sorted() {
            fail("$.\(key)", "is not allowed")
        }
        let version = template["schemaVersion"]
        let versionOK =
            version != nil && !isBoolean(version!) && (version as? NSNumber)?.doubleValue == Double(schemaVersion)
        if !versionOK {
            fail("$.schemaVersion", "must equal \(schemaVersion)")
        }
        let extends = template["extends"] as? String ?? standardName
        if extends != standardName {
            fail("$.extends", "must equal \(standardName)")
        }
        for key in ["name", "description"] {
            if let value = template[key], !(value is String) {
                fail("$.\(key)", "must be a string")
            } else if let text = template[key] as? String, text.count > 512 {
                fail("$.\(key)", "must be at most 512 characters")
            }
        }

        var normalized = standardTemplate()
        normalized["extends"] = standardName
        for key in ["name", "description"] {
            if let value = template[key] {
                normalized[key] = value
            }
        }

        if let assets = template["assets"] {
            if let overrides = assets as? [String: Any] {
                var merged = normalized["assets"] as? [String: Any] ?? [:]
                merged.merge(overrides) { _, new in new }
                if let checked = validateAssets(merged, fail: fail) {
                    normalized["assets"] = checked
                }
            } else {
                fail("$.assets", "must be an object")
            }
        }

        if let order = template["inlineOrder"] {
            if let list = order as? [Any] {
                var seen = Set<String>()
                for (index, item) in list.enumerated() {
                    let path = "$.inlineOrder[\(index)]"
                    guard let name = item as? String, inlineOrderValues.contains(name) else {
                        fail(path, "must be one of \(inlineOrderValues.joined(separator: ", "))")
                        continue
                    }
                    if seen.contains(name) {
                        fail(path, "must be unique")
                    }
                    seen.insert(name)
                }
                if list.count != inlineOrderValues.count || seen.count != inlineOrderValues.count {
                    fail("$.inlineOrder", "must contain every inline formatter exactly once")
                } else {
                    normalized["inlineOrder"] = list
                }
            } else {
                fail("$.inlineOrder", "must be an array")
            }
        }

        if let options = template["options"] {
            if let options = options as? [String: Any] {
                var merged = normalized["options"] as? [String: Any] ?? [:]
                for key in Set(options.keys).subtracting(optionKeys).sorted() {
                    fail("$.options.\(key)", "is not allowed")
                }
                for key in ["titleFallback", "richLinkImages"] {
                    if let value = options[key] {
                        guard isBoolean(value) else {
                            fail("$.options.\(key)", "must be a boolean")
                            continue
                        }
                        merged[key] = value
                    }
                }
                if let caption = options["richLinkImageCaption"] {
                    if let text = caption as? String, richLinkImageCaptions.contains(text) {
                        merged["richLinkImageCaption"] = text
                    } else {
                        fail("$.options.richLinkImageCaption", "must be 'none' or 'followingItalicParagraph'")
                    }
                }
                normalized["options"] = merged
            } else {
                fail("$.options", "must be an object")
            }
        }

        let rules = template["rules"] ?? [:]
        if let rules = rules as? [String: Any] {
            for ruleID in Set(rules.keys).subtracting(ruleIDs).sorted() {
                fail("$.rules.\(ruleID)", "unknown rule id")
            }
            var mergedRules = normalized["rules"] as? [String: Any] ?? [:]
            for ruleID in ruleIDs {
                guard let rule = rules[ruleID] else { continue }
                if let checked = validateRule(ruleID, rule, fail: fail) {
                    mergedRules[ruleID] = checked
                }
            }
            normalized["rules"] = mergedRules
        } else {
            fail("$.rules", "must be an object")
        }

        guard errors.isEmpty else {
            let detail = errors.map { "\($0.path): \($0.message)" }.joined(separator: "; ")
            throw NotesWriteError.invalid("invalid template: \(detail)")
        }
        return normalized
    }

    private static func validateAssets(
        _ value: [String: Any],
        fail: (String, String) -> Void
    ) -> [String: Any]? {
        for key in Set(value.keys).subtracting(assetKeys).sorted() {
            fail("$.assets.\(key)", "is not allowed")
        }
        guard let mode = value["mode"] as? String, assetModes.contains(mode) else {
            fail("$.assets.mode", "must be copy, reference, or omit")
            return nil
        }
        guard let style = value["pathStyle"] as? String, pathStyles.contains(style) else {
            fail("$.assets.pathStyle", "must be relative or absolute")
            return nil
        }
        guard let directory = value["directory"] as? String else {
            fail("$.assets.directory", "must be a string")
            return nil
        }
        validateTokens(directory, path: "$.assets.directory", fail: fail)
        let probe = tokenPattern.stringByReplacingMatches(
            in: directory,
            range: NSRange(directory.startIndex ..< directory.endIndex, in: directory),
            withTemplate: "segment"
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (probe as NSString).expandingTildeInPath
        if probe.isEmpty {
            fail("$.assets.directory", "must not be empty")
        } else if expanded.hasPrefix("/") || probe.split(separator: "/").contains("..") {
            fail("$.assets.directory", "must stay within the Markdown output directory")
        }
        return value
    }

    private static func validateRule(
        _ ruleID: String,
        _ raw: Any,
        fail: (String, String) -> Void
    ) -> [String: Any]? {
        let path = "$.rules.\(ruleID)"
        guard let rule = raw as? [String: Any] else {
            fail(path, "must be an object")
            return nil
        }
        for key in Set(rule.keys).subtracting(ruleKeys).sorted() {
            fail("\(path).\(key)", "is not allowed")
        }
        guard let mode = rule["mode"] as? String, ruleModes.contains(mode) else {
            fail("\(path).mode", "must be one of \(ruleModes.sorted().joined(separator: ", "))")
            return nil
        }
        let allowedForMode: Set<String> =
            [
                "wrap": ["mode", "before", "after", "join", "format"],
                "linePrefix": ["mode", "value", "join", "format"],
                "pattern": ["mode", "value", "join", "format"],
                "plain": ["mode", "join", "format"],
                "omit": ["mode", "join", "format"],
            ][mode] ?? []
        for key in Set(rule.keys).subtracting(allowedForMode).sorted() {
            fail("\(path).\(key)", "is not valid for mode \(mode)")
        }
        if mode == "wrap" {
            for key in ["before", "after"] {
                guard let text = rule[key] as? String else {
                    fail("\(path).\(key)", "must be a string")
                    continue
                }
                validateTokens(text, path: "\(path).\(key)", fail: fail)
            }
        } else if mode == "linePrefix" || mode == "pattern" {
            guard let text = rule["value"] as? String else {
                fail("\(path).value", "must be a string")
                return rule
            }
            validateTokens(text, path: "\(path).value", fail: fail)
        }
        if let join = rule["join"] {
            guard let text = join as? String, ruleJoins.contains(text) else {
                fail("\(path).join", "must be 'line' or 'paragraph'")
                return rule
            }
        }
        if let format = rule["format"] {
            if !drawingRuleIDs.contains(ruleID) {
                fail("\(path).format", "is only allowed for drawing attachment rules")
            } else if (format as? String) != "svg" {
                fail("\(path).format", "must be 'svg'")
            }
        }
        return rule
    }

    private static func validateTokens(
        _ value: String,
        path: String,
        fail: (String, String) -> Void
    ) {
        let range = NSRange(value.startIndex ..< value.endIndex, in: value)
        for match in tokenPattern.matches(in: value, range: range) {
            guard let nameRange = Range(match.range(at: 1), in: value) else { continue }
            let name = String(value[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !placeholders.contains(name) {
                fail(path, "unknown placeholder '{{\(name)}}}'")
            }
        }
        let stripped = tokenPattern.stringByReplacingMatches(in: value, range: range, withTemplate: "")
        if stripped.contains("{{") || stripped.contains("}}") {
            fail(path, "contains an unmatched or malformed placeholder")
        }
    }

    /// Whether a value nests containers past the engine's 64-level limit,
    /// counted iteratively as its `validate_json_nesting` counts.
    private static func exceedsDepth(_ value: Any) -> Bool {
        var stack: [(Any, Int)] = [(value, 1)]
        while let (item, depth) = stack.popLast() {
            let children: [Any]
            if let dict = item as? [String: Any] {
                children = Array(dict.values)
            } else if let list = item as? [Any] {
                children = list
            } else {
                continue
            }
            if depth > maximumDepth { return true }
            for child in children {
                stack.append((child, depth + 1))
            }
        }
        return false
    }

    /// The slug a saved template name must match, or nil.
    static func validName(_ name: String) -> String? {
        let pattern = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9_-]{0,63}$")
        let range = NSRange(name.startIndex ..< name.endIndex, in: name)
        guard let match = pattern.firstMatch(in: name, range: range) else { return nil }
        return match.range.location == 0 && match.range.length == range.length ? name : nil
    }
}

/// The saved Markdown export templates, one validated JSON file per template in
/// iMCP's Application Support folder (a 0700 folder of 0600 files), mirroring
/// the Notes engine's template store and `NotesSavedSearchStore` here. The
/// template is stored as given, overrides and all; validation fills the
/// standard template in only for the returned normalized form.
final class NotesTemplateStore: @unchecked Sendable {
    static var defaultDirectory: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP/NotesTemplates")
    }

    let directory: URL
    private let lock = NSLock()

    init(directory: URL = NotesTemplateStore.defaultDirectory) {
        self.directory = directory
    }

    /// The saved templates, by name. A missing folder is no templates, and a
    /// corrupt or unsafe entry is skipped, never trusted.
    func list() -> [NotesTemplateSummary] {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            return []
        }
        secureDirectory()
        let names = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
            .sorted()
        return names.compactMap { filename -> NotesTemplateSummary? in
            let name = String(filename.dropLast(".json".count))
            guard NotesTemplates.validName(name) != nil, name != NotesTemplates.standardName,
                let template = try? loadLocked(name),
                let url = try? fileURL(name),
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
            else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return NotesTemplateSummary(
                name: name,
                description: template["description"] as? String ?? "",
                schemaVersion: (template["schemaVersion"] as? NSNumber)?.intValue,
                modified: formatter.string(from: modified)
            )
        }
    }

    /// One saved template as stored, or the built-in standard template.
    func load(_ name: String) throws -> [String: Any] {
        if name == NotesTemplates.standardName {
            return NotesTemplates.standardTemplate()
        }
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked(name)
    }

    /// Validates and saves a template, refusing to replace one without force,
    /// and returns the engine's receipt fields.
    func save(name: String, template: [String: Any], force: Bool = false) throws -> [String: Any] {
        try mutableName(name)
        _ = try NotesTemplates.validated(template)
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: template,
                options: [.sortedKeys, .prettyPrinted]
            )
        } catch {
            throw NotesWriteError.invalid("template cannot be serialized: \(error.localizedDescription)")
        }
        guard data.count <= NotesTemplates.maximumBytes else {
            throw NotesWriteError.invalid(
                "template exceeds the \(NotesTemplates.maximumBytes)-byte limit"
            )
        }
        lock.lock()
        defer { lock.unlock() }
        secureDirectory()
        let destination = try fileURL(name)
        let fm = FileManager.default
        let existed = fileExists(destination)
        if existed {
            guard isRegularFile(destination) else {
                throw NotesWriteError.invalid("template is not a regular file: \(destination.lastPathComponent)")
            }
            guard force else {
                throw NotesWriteError.invalid(
                    "template already exists: \(name); pass force to replace it"
                )
            }
        }
        let temporary = directory.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            if force {
                if existed {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: temporary, to: destination)
            } else {
                try fm.linkItem(at: temporary, to: destination)
                try? fm.removeItem(at: temporary)
            }
        } catch {
            try? fm.removeItem(at: temporary)
            if !force, existed == false, fm.fileExists(atPath: destination.path) {
                throw NotesWriteError.invalid(
                    "template already exists: \(name); pass force to replace it"
                )
            }
            throw NotesWriteError.invalid("cannot save template \(name): \(error.localizedDescription)")
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return [
            "status": existed ? "updated" : "created",
            "name": name,
            "path": destination.path,
            "schemaVersion": template["schemaVersion"] as? NSNumber ?? NSNumber(value: NotesTemplates.schemaVersion),
        ]
    }

    /// Deletes one saved template.
    func delete(_ name: String) throws -> [String: Any] {
        try mutableName(name)
        lock.lock()
        defer { lock.unlock() }
        let destination = try fileURL(name)
        guard isRegularFile(destination) else {
            throw NotesWriteError.invalid("template not found: \(name)")
        }
        do {
            try FileManager.default.removeItem(at: destination)
        } catch {
            throw NotesWriteError.invalid("cannot delete template \(name): \(error.localizedDescription)")
        }
        return ["status": "deleted", "name": name, "path": destination.path]
    }

    private func mutableName(_ name: String) throws {
        guard NotesTemplates.validName(name) != nil else {
            throw NotesWriteError.invalid("template name must match [a-z0-9][a-z0-9_-]{0,63}")
        }
        guard name != NotesTemplates.standardName else {
            throw NotesWriteError.invalid("\(name) is built in and cannot be saved or deleted")
        }
    }

    private func loadLocked(_ name: String) throws -> [String: Any] {
        guard NotesTemplates.validName(name) != nil else {
            throw NotesWriteError.invalid("template name must match [a-z0-9][a-z0-9_-]{0,63}")
        }
        let url = try fileURL(name)
        guard isRegularFile(url) else {
            throw NotesWriteError.invalid("template not found: \(name)")
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= NotesTemplates.maximumBytes else {
            throw NotesWriteError.invalid(
                "template \(name) exceeds the \(NotesTemplates.maximumBytes)-byte limit"
            )
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw NotesWriteError.invalid("cannot read template \(name): \(error.localizedDescription)")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw NotesWriteError.invalid("template \(name) is not valid JSON: \(error.localizedDescription)")
        }
        _ = try NotesTemplates.validated(parsed)
        guard let dict = parsed as? [String: Any] else {
            throw NotesWriteError.invalid("template \(name) is not valid JSON")
        }
        return dict
    }

    private func fileURL(_ name: String) throws -> URL {
        guard NotesTemplates.validName(name) != nil else {
            throw NotesWriteError.invalid("template name must match [a-z0-9][a-z0-9_-]{0,63}")
        }
        return directory.appendingPathComponent("\(name).json")
    }

    private func fileExists(_ url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private func secureDirectory() {
        let fm = FileManager.default
        if ((try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory) != true {
            try? fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}

/// The fixed script of the tools that organize and edit notes, and the calls that run its handlers.
///
/// As in `NotesScripts`, every value is a handler argument, never part of the script's text.
/// The script raises errors numbered 4001 and up, with messages that say what went wrong.
enum NotesOrganizeScripts {
    static let source = NotesScripts.source + "\n" + organizeSource

    static let organizeSource = """
        -- Local ISO 8601 text of a date, without a time zone.
        on isoDate(theDate)
        	return (theDate as «class isot» as string)
        end isoDate

        -- The note with the id, which is the id that Notes gives it.
        on findNote(noteID)
        	tell application "Notes"
        		try
        			set theNote to note id noteID
        			set ignored to id of theNote
        			return theNote
        		on error
        			error "There is no note with the id: " & noteID number 4004
        		end try
        	end tell
        end findNote

        -- The name of the account that holds a folder, found through the folders that contain it.
        on accountNameOf(theFolder)
        	tell application "Notes"
        		set walker to container of theFolder
        		repeat while (class of walker) is folder
        			set walker to container of walker
        		end repeat
        		return name of walker
        	end tell
        end accountNameOf

        -- The folders directly inside an account or a folder.
        -- A folder deleted moments ago can still be listed while none of its properties can be read; it is skipped.
        on childFolders(parentRef)
        	set found to {}
        	tell application "Notes"
        		set parentID to id of parentRef
        		repeat with candidate in (folders of parentRef)
        			try
        				if (id of (container of candidate)) is parentID then set end of found to contents of candidate
        			end try
        		end repeat
        	end tell
        	return found
        end childFolders

        -- A note's fields: id, title, folder id, folder name, created, modified, plain text, HTML,
        -- whether it is locked, whether it is shared, how many attachments it has, and its account's name.
        -- A locked note's text can't be read, so it has none.
        on getNote(noteID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		set isLocked to password protected of theNote
        		set thePlain to ""
        		set theBody to ""
        		if not isLocked then
        			set thePlain to plaintext of theNote
        			set theBody to body of theNote
        		end if
        		set theFolder to container of theNote
        		return {id of theNote, name of theNote, id of theFolder, name of theFolder, my isoDate(creation date of theNote), my isoDate(modification date of theNote), thePlain, theBody, isLocked as text, (shared of theNote) as text, (count of attachments of theNote) as text, my accountNameOf(theFolder)}
        	end tell
        end getNote

        -- Lists the notes of a folder, or of every folder of an account when the path is empty,
        -- as id, title, folder name, folder id, and modified date for each note.
        on listNotes(accountName, folderPath)
        	set theAccount to my resolveAccount(accountName)
        	set scopes to {}
        	if (count of folderPath) > 0 then
        		set scopes to {my resolveFolder(accountName, folderPath, false)}
        	else
        		tell application "Notes" to set scopes to folders of theAccount
        	end if
        	set results to {}
        	repeat with scope in scopes
        		-- A folder deleted moments ago can still be listed while none of its properties can be read; it is skipped.
        		set noteIDs to {}
        		try
        			tell application "Notes"
        				set folderName to name of scope
        				set folderID to id of scope
        				set noteIDs to id of every note of scope
        				set noteNames to name of every note of scope
        				set noteDates to modification date of every note of scope
        			end tell
        		end try
        		-- Across the account, a smart folder lists notes that live in other folders, so each would come twice.
        		-- A smart folder is never a note's container: one whose first note lives elsewhere is skipped.
        		if (count of folderPath) is 0 and (count of noteIDs) > 0 then
        			try
        				-- Notes can't read "id of container of note 1 of scope" in one step; it can in two.
        				tell application "Notes"
        					set firstNote to note 1 of scope
        					set home to container of firstNote
        					set homeID to id of home
        				end tell
        				if homeID is not folderID then set noteIDs to {}
        			end try
        		end if
        		repeat with position from 1 to (count of noteIDs)
        			set end of results to item position of noteIDs
        			set end of results to item position of noteNames
        			set end of results to folderName
        			set end of results to folderID
        			set end of results to my isoDate(item position of noteDates)
        		end repeat
        	end repeat
        	return results
        end listNotes

        -- The notes that are selected in the Notes window, as id, title, folder name, folder id, and modified date.
        on selectedNotes()
        	set results to {}
        	tell application "Notes"
        		repeat with theNote in (selection as list)
        			set theFolder to container of theNote
        			set end of results to id of theNote
        			set end of results to name of theNote
        			set end of results to name of theFolder
        			set end of results to id of theFolder
        			set end of results to my isoDate(modification date of theNote)
        		end repeat
        	end tell
        	return results
        end selectedNotes

        -- The default account and its default folder: account id, account name, folder id, folder name.
        on defaultLocation()
        	tell application "Notes"
        		set theAccount to default account
        		set theFolder to default folder of theAccount
        		return {id of theAccount, name of theAccount, id of theFolder, name of theFolder}
        	end tell
        end defaultLocation

        -- Every folder of an account, with the folders inside them, as id, name, parent id, account name, and note count.
        on listFolders(accountName)
        	set theAccount to my resolveAccount(accountName)
        	set results to {}
        	tell application "Notes" to set accountLabel to name of theAccount
        	return my collectFolders(theAccount, "", accountLabel, results, 0)
        end listFolders

        on collectFolders(parentRef, parentID, accountLabel, results, depth)
        	if depth > 10 then return results
        	repeat with theFolder in my childFolders(parentRef)
        		tell application "Notes"
        			set folderID to id of theFolder
        			set end of results to folderID
        			set end of results to name of theFolder
        			set end of results to parentID
        			set end of results to accountLabel
        			set end of results to (count of notes of theFolder) as text
        		end tell
        		set results to my collectFolders(contents of theFolder, folderID, accountLabel, results, depth + 1)
        	end repeat
        	return results
        end collectFolders

        -- Replaces a note's HTML, but only while its plain text is still expectedPlain.
        -- A locked note, or one with attachments, is refused, because the HTML would drop them.
        on updateNote(noteID, expectedPlain, newBody)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if password protected of theNote then error "The note is locked with a password" number 4005
        		if (count of attachments of theNote) > 0 then error "The note has attachments, which replacing its text would drop" number 4006
        		considering case
        			set isCurrent to ((plaintext of theNote) is expectedPlain)
        		end considering
        		if not isCurrent then error "The note changed after it was read" number 4007
        		set body of theNote to newBody
        		return {id of theNote, name of theNote, my isoDate(modification date of theNote)}
        	end tell
        end updateNote

        -- Adds HTML to the end of a note's HTML, with the same refusals and guard as updateNote.
        on appendToNote(noteID, expectedPlain, checkExpected, addition)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if password protected of theNote then error "The note is locked with a password" number 4005
        		if (count of attachments of theNote) > 0 then error "The note has attachments, which rewriting its text would drop" number 4006
        		if checkExpected then
        			considering case
        				set isCurrent to ((plaintext of theNote) is expectedPlain)
        			end considering
        			if not isCurrent then error "The note changed after it was read" number 4007
        		end if
        		set body of theNote to (body of theNote) & addition
        		return {id of theNote, name of theNote, my isoDate(modification date of theNote)}
        	end tell
        end appendToNote

        -- Moves a note to Recently Deleted, from which Notes can restore it. Nothing is erased.
        -- With checkExpected, only while the note's plain text is still expectedPlain.
        on deleteNote(noteID, expectedPlain, checkExpected)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if checkExpected then
        			considering case
        				set isCurrent to ((plaintext of theNote) is expectedPlain)
        			end considering
        			if not isCurrent then error "The note changed after it was read" number 4007
        		end if
        		set theName to name of theNote
        		delete theNote
        		return {noteID, theName}
        	end tell
        end deleteNote

        -- The folder with the id, which is the id that Notes gives it.
        on findFolder(folderID)
        	tell application "Notes"
        		try
        			set theFolder to folder id folderID
        			set ignored to id of theFolder
        			return theFolder
        		on error
        			error "There is no folder with the id: " & folderID number 4002
        		end try
        	end tell
        end findFolder

        -- Moves a note into a folder, found by path (accountName and folderPath) or, when folderID is not empty, by id.
        -- It returns the note's id, which a move to another account changes, its name, and the folder's name.
        -- The move command's own result is not used: Notes returns nothing from it on some versions.
        on moveNote(noteID, accountName, folderPath, folderID)
        	set theNote to my findNote(noteID)
        	if folderID is not "" then
        		set targetFolder to my findFolder(folderID)
        	else
        		if (count of folderPath) is 0 then error "A folder path is required" number 4008
        		set targetFolder to my resolveFolder(accountName, folderPath, false)
        	end if
        	tell application "Notes"
        		set theName to name of theNote
        		set createdAt to creation date of theNote
        		set folderName to name of targetFolder
        		move theNote to targetFolder
        		set newID to noteID
        		try
        			set newID to id of theNote
        		on error
        			-- The note's id changed with the move, so find it in the folder it went to.
        			repeat with candidate in (notes of targetFolder)
        				if (name of candidate) is theName and (creation date of candidate) is createdAt then
        					set newID to id of candidate
        					exit repeat
        				end if
        			end repeat
        		end try
        		return {newID, theName, folderName}
        	end tell
        end moveNote

        -- Renames a folder, refusing a name that a sibling has.
        on renameFolder(accountName, folderPath, newName)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes" to set parentRef to container of theFolder
        	set existing to my findChild(parentRef, newName)
        	if existing is not missing value then error "There is already a folder named: " & newName number 4003
        	tell application "Notes"
        		set name of theFolder to newName
        		return {id of theFolder, name of theFolder}
        	end tell
        end renameFolder

        -- Checks a folder before it is deleted, and changes nothing: Notes' scripting delete leaves an iCloud folder in
        -- place, so the folder itself is deleted elsewhere. A folder that holds notes or folders is refused unless
        -- deleteContents is true, and the account's default folder always is.
        -- It returns the folder's id and name, and how many notes and folders it holds.
        on folderToDelete(accountName, folderPath, deleteContents)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theAccount to my resolveAccount(accountName)
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes"
        		if (id of theFolder) is (id of (default folder of theAccount)) then error "The default folder can't be deleted" number 4009
        		set noteTotal to count of notes of theFolder
        	end tell
        	set subfolderTotal to count of my childFolders(theFolder)
        	if (noteTotal > 0 or subfolderTotal > 0) and not deleteContents then
        		error "The folder holds " & noteTotal & " notes and " & subfolderTotal & " folders; pass deleteContents to delete it with them" number 4010
        	end if
        	tell application "Notes" to return {id of theFolder, name of theFolder, noteTotal as text, subfolderTotal as text}
        end folderToDelete

        -- The notes of a folder and of every folder inside it, as id, title, and attachment count for each note.
        on folderNoteTree(accountName, folderPath)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	return my notesUnder(my resolveFolder(accountName, folderPath, false))
        end folderNoteTree

        on notesUnder(theFolder)
        	set results to {}
        	tell application "Notes"
        		repeat with theNote in (notes of theFolder)
        			set end of results to id of theNote
        			set end of results to name of theNote
        			set end of results to (count of attachments of theNote) as text
        		end repeat
        	end tell
        	repeat with child in my childFolders(theFolder)
        		set results to results & my notesUnder(contents of child)
        	end repeat
        	return results
        end notesUnder

        -- Counts the folders named folderName that Notes itself lists directly in an account (flat) and
        -- directly under a folder of that account with the parent name (nested), as texts. Exact names
        -- only, as the Notes engine's sync-push --verify-folder check counts them. A folder counts as a
        -- child only when its container is the account or the parent, because some versions also list
        -- nested folders among an account's folders.
        on folderAdoptionCounts(accountName, folderName, parentName)
        	set theAccount to my resolveAccount(accountName)
        	set flatCount to 0
        	set nestedCount to 0
        	tell application "Notes"
        		considering case
        			repeat with candidate in (folders of theAccount)
        				try
        					if (name of candidate) is folderName and (id of (container of candidate)) is (id of theAccount) then set flatCount to flatCount + 1
        				end try
        			end repeat
        			if parentName is not "" then
        				repeat with parentFolder in (folders of theAccount)
        					try
        						if (name of parentFolder) is parentName and (id of (container of parentFolder)) is (id of theAccount) then
        							repeat with candidate in (folders of parentFolder)
        								try
        									if (name of candidate) is folderName and (id of (container of candidate)) is (id of parentFolder) then set nestedCount to nestedCount + 1
        								end try
        							end repeat
        						end if
        					end try
        				end repeat
        			end if
        		end considering
        	end tell
        	return {flatCount as text, nestedCount as text}
        end folderAdoptionCounts

        -- Shows a note in the Notes window.
        on showNote(noteID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		activate
        		show theNote
        		return {id of theNote, name of theNote}
        	end tell
        end showNote

        -- Shows a folder in the Notes window.
        on showFolder(accountName, folderPath)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes"
        		activate
        		show theFolder
        		return {id of theFolder, name of theFolder}
        	end tell
        end showFolder

        -- Shows an account in the Notes window.
        on showAccount(accountName)
        	set theAccount to my resolveAccount(accountName)
        	tell application "Notes"
        		activate
        		show theAccount
        		return {id of theAccount, name of theAccount}
        	end tell
        end showAccount

        -- Shows one of a note's attachments in the Notes window.
        on showAttachment(noteID, attachmentID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		set found to missing value
        		repeat with theAttachment in (attachments of theNote)
        			if (id of theAttachment) is attachmentID then set found to contents of theAttachment
        		end repeat
        		if found is missing value then error "The note has no attachment with the id: " & attachmentID number 4004
        		activate
        		show found
        		return {attachmentID, name of found}
        	end tell
        end showAttachment

        -- A note's attachments, as id, name, content identifier, URL, and created date for each.
        -- Some attachments, tables among them, have no name or no id, which scripting reports as missing value,
        -- so each field is read in a try and left empty when it has no value. A field is never missing from the list.
        on listAttachments(noteID)
        	set theNote to my findNote(noteID)
        	set results to {}
        	tell application "Notes"
        		repeat with theAttachment in (attachments of theNote)
        			set theID to ""
        			try
        				set theID to (id of theAttachment) as text
        			end try
        			set theName to ""
        			try
        				set theName to (name of theAttachment) as text
        			end try
        			set theURL to ""
        			try
        				set theURL to (URL of theAttachment) as text
        			end try
        			set theCID to ""
        			try
        				set theCID to (content identifier of theAttachment) as text
        			end try
        			set theCreated to ""
        			try
        				set theCreated to my isoDate(creation date of theAttachment)
        			end try
        			set end of results to theID
        			set end of results to theName
        			set end of results to theCID
        			set end of results to theURL
        			set end of results to theCreated
        		end repeat
        	end tell
        	return results
        end listAttachments

        -- Adds the file at filePath to the end of a note. Notes itself reads the file.
        on addAttachment(noteID, filePath)
        	set theNote to my findNote(noteID)
        	set theFile to POSIX file filePath
        	tell application "Notes"
        		set newAttachment to make new attachment at end of attachments of theNote with data theFile
        		return {id of newAttachment, name of newAttachment, id of theNote}
        	end tell
        end addAttachment

        -- Saves an attachment of a note to filePath. Notes itself writes the file.
        on saveAttachment(noteID, attachmentID, filePath)
        	set theNote to my findNote(noteID)
        	set theFile to POSIX file filePath
        	tell application "Notes"
        		set found to missing value
        		repeat with theAttachment in (attachments of theNote)
        			if (id of theAttachment) is attachmentID then set found to contents of theAttachment
        		end repeat
        		if found is missing value then error "The note has no attachment with the id: " & attachmentID number 4004
        		save found in theFile
        		return {attachmentID, name of found}
        	end tell
        end saveAttachment
        """

    private static func call(_ name: String, _ parameters: [NSAppleScript.Subroutine.Parameter])
        -> NSAppleScript.Subroutine
    {
        NSAppleScript.Subroutine(name, parameters)
    }

    static func getNote(_ id: String) -> NSAppleScript.Subroutine { call("getNote", [.string(id)]) }

    static func listNotes(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("listNotes", [.string(account ?? ""), .strings(folder.components)])
    }

    static let selectedNotes = call("selectedNotes", [])
    static let defaultLocation = call("defaultLocation", [])

    static func listFolders(account: String?) -> NSAppleScript.Subroutine {
        call("listFolders", [.string(account ?? "")])
    }

    static func updateNote(id: String, expectedPlainText: String, bodyHTML: String) -> NSAppleScript.Subroutine {
        call("updateNote", [.string(id), .string(expectedPlainText), .string(bodyHTML)])
    }

    static func appendToNote(id: String, expectedPlainText: String?, additionHTML: String) -> NSAppleScript.Subroutine {
        call(
            "appendToNote",
            [.string(id), .string(expectedPlainText ?? ""), .boolean(expectedPlainText != nil), .string(additionHTML)]
        )
    }

    static func deleteNote(_ id: String, expectedPlainText: String?) -> NSAppleScript.Subroutine {
        call(
            "deleteNote",
            [.string(id), .string(expectedPlainText ?? ""), .boolean(expectedPlainText != nil)]
        )
    }

    /// Moves to the folder at `folder`, or to the folder with the scripting id `folderID` when it is given.
    static func moveNote(id: String, account: String?, folder: NotesFolderPath, folderID: String? = nil)
        -> NSAppleScript.Subroutine
    {
        call("moveNote", [.string(id), .string(account ?? ""), .strings(folder.components), .string(folderID ?? "")])
    }

    static func renameFolder(account: String?, folder: NotesFolderPath, newName: String) -> NSAppleScript.Subroutine {
        call("renameFolder", [.string(account ?? ""), .strings(folder.components), .string(newName)])
    }

    /// Checks the folder before it is deleted, and changes nothing: id, name, how many notes, how many folders.
    static func folderToDelete(account: String?, folder: NotesFolderPath, deleteContents: Bool)
        -> NSAppleScript.Subroutine
    {
        call("folderToDelete", [.string(account ?? ""), .strings(folder.components), .boolean(deleteContents)])
    }

    /// Every note in the folder and the folders inside it: id, title, and attachment count for each.
    static func folderNoteTree(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("folderNoteTree", [.string(account ?? ""), .strings(folder.components)])
    }

    /// How many folders of that exact name Notes lists in the account directly, and under a same-named parent.
    static func folderAdoptionCounts(account: String, name: String, parent: String?) -> NSAppleScript.Subroutine {
        call("folderAdoptionCounts", [.string(account), .string(name), .string(parent ?? "")])
    }

    static func showNote(_ id: String) -> NSAppleScript.Subroutine { call("showNote", [.string(id)]) }

    static func showFolder(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("showFolder", [.string(account ?? ""), .strings(folder.components)])
    }

    static func showAccount(_ account: String?) -> NSAppleScript.Subroutine {
        call("showAccount", [.string(account ?? "")])
    }

    static func showAttachment(id: String, attachmentID: String) -> NSAppleScript.Subroutine {
        call("showAttachment", [.string(id), .string(attachmentID)])
    }

    static func listAttachments(_ id: String) -> NSAppleScript.Subroutine { call("listAttachments", [.string(id)]) }

    static func addAttachment(id: String, path: String) -> NSAppleScript.Subroutine {
        call("addAttachment", [.string(id), .string(path)])
    }

    static func saveAttachment(id: String, attachmentID: String, path: String) -> NSAppleScript.Subroutine {
        call("saveAttachment", [.string(id), .string(attachmentID), .string(path)])
    }
}

/// What a note holds, read from the Notes database for a note named by its scripting id.
/// It throws when that can't be read.
typealias NotesTraitLookup = @Sendable (String) async throws -> NoteTraits

/// Refuses to rewrite a note whose body holds structure that scripting can't carry.
///
/// `notes_update` and `notes_append` set the note's whole HTML body, and the HTML that scripting
/// exports hides what the note really holds: a checklist is a plain list, a link has no `href`, and
/// a tag is an inline attachment. So the structure is read from the database (`NoteTraits`), and the
/// guard fails closed: a note whose structure can't be read is refused. A shared note is refused too,
/// because a rewrite replaces the collaborators' edits. `notes_edit` and `notes_append_rich` go through Notes' own
/// editor and keep all of these.
enum NotesRewriteGuard {
    /// What a rewrite of this note would damage, in the words used in the refusal.
    static func hazards(shared: Bool, plainText: String, traits: NoteTraits?) -> [String] {
        var found: [String] = []
        if shared { found.append("it is shared") }
        // An inline attachment, such as a tag or a link card, shows in scripting's plain text as U+FFFC.
        if plainText.contains("\u{FFFC}") { found.append("it has inline objects") }
        guard let traits else { return found }
        if traits.features.contains(.checklist) { found.append("it has a checklist") }
        if traits.features.contains(.table) { found.append("it has a table") }
        if traits.features.contains(.link) { found.append("it has links") }
        if !traits.tags.isEmpty { found.append("it has native tags") }
        return found
    }

    /// Whether scripting can rewrite a note without loss.
    enum Verdict: Equatable {
        /// Scripting can rewrite it (a locked note counts: the script refuses it with its own reason).
        case safe
        /// A rewrite would lose these.
        case structure([String])
        /// The note's structure could not be read, for this reason.
        case unchecked(String)
    }

    static let settingHint =
        "Or turn on \"Private Notes features\" in iMCP+ Settings under Notes: then notes_update and notes_append make this change through Notes' own editor and keep the note's structure."

    /// What stands in the way of a scripting rewrite of this note.
    static func check(_ note: NotesScriptNote, lookup: NotesTraitLookup) async -> Verdict {
        if note.isPasswordProtected { return .safe }
        // These need no database read.
        var found = hazards(shared: note.isShared, plainText: note.plainText, traits: nil)
        if note.attachmentCount > 0 { found.append("it has attachments") }
        if !found.isEmpty { return .structure(found) }
        let traits: NoteTraits
        do {
            traits = try await lookup(note.id)
        } catch {
            return .unchecked(error.localizedDescription)
        }
        found = hazards(shared: false, plainText: "", traits: traits)
        return found.isEmpty ? .safe : .structure(found)
    }

    /// The refusal for a note that scripting can't rewrite, when Notes' own editor can't be used instead.
    static func refusal(_ verdict: Verdict, tool: String) -> NotesWriteError? {
        switch verdict {
        case .safe:
            return nil
        case .structure(let found):
            return .invalid(
                "\(tool) would rewrite the whole note and lose its structure, because \(found.joined(separator: ", ")). Nothing was written. Use notes_edit to change part of this note, or notes_append_rich to add text to it. \(settingHint)"
            )
        case .unchecked(let reason):
            return .invalid(
                "\(tool) could not check the note's structure (\(reason)), so nothing was written. Use notes_edit to change part of the note, or notes_append_rich to add to it; both keep its structure. \(settingHint)"
            )
        }
    }

    /// Throws when the note can't be rewritten without loss, or when that can't be checked.
    static func requireSafeToRewrite(
        _ note: NotesScriptNote,
        tool: String,
        lookup: NotesTraitLookup
    ) async throws {
        if let refusal = refusal(await check(note, lookup: lookup), tool: tool) { throw refusal }
    }
}

/// Makes `notes_update` and `notes_append` for a note that scripting can't rewrite without loss (links, checklists,
/// tables, tags, inline objects, attachments, a shared note) through `notes_edit`'s native path instead, while
/// Private Notes features are on. That path edits the note in Notes' own editor, keeps what it doesn't touch, and
/// checks the content hash and the note's revision before it writes. Its limits stay: an edit that would change a
/// table or an attachment is refused with the reason.
///
/// `notes_append` adds the text as new paragraphs at the end. `notes_update` puts the title and body in as new
/// paragraphs at the top, then deletes the old paragraphs with `keep_attachments`, so attachments and tables stay
/// (after the new text) and everything else is replaced.
///
/// Markdown's inline marks are kept as Notes' own formatting: `[text](url)` becomes text with a link, `**bold**` and
/// `__bold__` bold, `*italic*` and `_italic_` italic, `~~text~~` strikethrough. Each becomes a `format_text` edit on
/// exactly the text it covers (`find` with the `occurrence` that names that spot), applied after the paragraphs are in.
struct NotesRichRewrite: Sendable {
    /// Whether Private Notes features are on now.
    var isEnabled: @Sendable () -> Bool
    /// How many paragraphs the note has, as `notes_edit` counts them.
    var paragraphCount: @Sendable (_ scriptID: String) async throws -> Int
    /// Runs `notes_edit` with these arguments.
    var edit: @Sendable (_ arguments: [String: Any]) async throws -> [String: Any]

    /// The `notes_edit` arguments that add `text` at the end of the note. `existing` is how many paragraphs the note
    /// has now, where the new ones start; without it, inline Markdown marks are dropped and links become "text (url)".
    static func appendArguments(
        id: String,
        expectedHash: String,
        text: String,
        format: NotesContentFormat,
        linkify: Bool,
        existing: Int? = nil
    ) -> [String: Any] {
        let parsed = parse(text, format: format)
        let (new, formats) = place(parsed, firstIndex: existing, budget: NotesEdit.maxEdits - chunkCount(parsed.count))
        var edits = chunks(new).map { chunk -> [String: Any] in
            ["op": "insert_paragraphs", "paragraphs": chunk, "position": ["end": true]]
        }
        edits += formats
        return ["id": id, "expectedContentHash": expectedHash, "linkify": linkify, "edits": edits]
    }

    /// The `notes_edit` arguments that replace the note's text with `title` and `body`, keeping its attachments and
    /// tables. `existing` is how many paragraphs the note has now.
    static func updateArguments(
        id: String,
        expectedHash: String,
        title: String,
        body: String,
        format: NotesContentFormat,
        linkify: Bool,
        existing: Int
    ) -> [String: Any] {
        let parsed = parse(body, format: format)
        let fixed = chunkCount(parsed.count + 1) + (existing > 0 ? 1 : 0)
        // The title is paragraph 0, so the body's paragraphs start at 1.
        let (bodyParagraphs, formats) = place(parsed, firstIndex: 1, budget: NotesEdit.maxEdits - fixed)
        let new: [[String: Any]] = [["text": title, "style": "title"]] + bodyParagraphs
        var edits: [[String: Any]] = []
        var placed = 0
        for chunk in chunks(new) {
            let position: [String: Any] = placed == 0 ? ["before": ["index": 0]] : ["after": ["index": placed - 1]]
            edits.append(["op": "insert_paragraphs", "paragraphs": chunk, "position": position])
            placed += chunk.count
        }
        if existing > 0 {
            edits.append([
                "op": "delete_range", "from": ["index": placed], "to": ["index": placed + existing - 1],
                "keep_attachments": true,
            ])
        }
        edits += formats
        return ["id": id, "expectedContentHash": expectedHash, "linkify": linkify, "edits": edits]
    }

    private static func chunkCount(_ paragraphs: Int) -> Int {
        (paragraphs + NotesEdit.maxParagraphs - 1) / NotesEdit.maxParagraphs
    }

    private static func chunks(_ paragraphs: [[String: Any]]) -> [[[String: Any]]] {
        stride(from: 0, to: paragraphs.count, by: NotesEdit.maxParagraphs).map {
            Array(paragraphs[$0 ..< min($0 + NotesEdit.maxParagraphs, paragraphs.count)])
        }
    }

    /// One new paragraph: its style fields, its text without Markdown's inline marks and what those marks cover, and
    /// the text to use when the marks can't be applied (links as "text (url)", no other marks).
    struct Paragraph {
        var fields: [String: Any]
        var text: String
        var marks: [InlineMark]
        var plain: String
    }

    /// The paragraphs as `insert_paragraphs` takes them, and the `format_text` edits for their marks. A paragraph
    /// whose marks can't each be named exactly, or that would take the call past `budget` edits, gets its plain text.
    private static func place(
        _ paragraphs: [Paragraph],
        firstIndex: Int?,
        budget: Int
    ) -> ([[String: Any]], [[String: Any]]) {
        var remaining = budget
        var out: [[String: Any]] = []
        var formats: [[String: Any]] = []
        for (offset, paragraph) in paragraphs.enumerated() {
            var fields = paragraph.fields
            if paragraph.marks.isEmpty {
                fields["text"] = paragraph.text
            } else if let first = firstIndex,
                let edits = formatEdits(paragraph.marks, text: paragraph.text, paragraph: first + offset),
                edits.count <= remaining
            {
                fields["text"] = paragraph.text
                formats += edits
                remaining -= edits.count
            } else {
                fields["text"] = paragraph.plain
            }
            out.append(fields)
        }
        return (out, formats)
    }

    /// The paragraphs of `text`. Markdown's headings, lists, checklists and code blocks become Notes' own styles,
    /// and its inline marks are read out of the text (`inlineMarkdown`).
    static func parse(_ text: String, format: NotesContentFormat) -> [Paragraph] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard format == .markdown else {
            return lines.map { Paragraph(fields: [:], text: $0, marks: [], plain: $0) }
        }
        var out: [Paragraph] = []
        var inCode = false
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                out.append(Paragraph(fields: ["style": "monospaced"], text: line, marks: [], plain: line))
                continue
            }
            let (fields, rest) = markdownParagraph(line)
            let rich = inlineMarkdown(rest)
            out.append(
                Paragraph(
                    fields: fields,
                    text: rich.text,
                    marks: rich.marks,
                    plain: inlineMarkdown(rest, linksAsText: true).text
                )
            )
        }
        return out
    }

    /// The paragraphs of `text` as `insert_paragraphs` takes them, with inline marks taken out of the text.
    static func paragraphs(_ text: String, format: NotesContentFormat) -> [[String: Any]] {
        parse(text, format: format).map { paragraph in
            var fields = paragraph.fields
            fields["text"] = paragraph.text
            return fields
        }
    }

    /// A Markdown line's style fields and the text after its block marker.
    private static func markdownParagraph(_ line: String) -> ([String: Any], String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        func rest(_ prefix: String) -> String { String(trimmed.dropFirst(prefix.count)) }
        for (prefix, checked) in [
            ("- [ ] ", false), ("* [ ] ", false), ("- [x] ", true), ("- [X] ", true), ("* [x] ", true),
        ]
        where trimmed.hasPrefix(prefix) {
            return (["style": "checklist", "checked": checked], rest(prefix))
        }
        for (prefix, style) in [("### ", "subheading"), ("## ", "subheading"), ("# ", "heading")]
        where trimmed.hasPrefix(prefix) {
            return (["style": style], rest(prefix))
        }
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            return (["style": "bulleted"], rest(prefix))
        }
        if let match = trimmed.range(of: #"^\d+[.)] "#, options: .regularExpression) {
            return (["style": "numbered"], String(trimmed[match.upperBound...]))
        }
        if trimmed.hasPrefix("> ") { return ([:], rest("> ")) }
        return ([:], line)
    }

    // MARK: - Inline marks

    /// A stretch of a paragraph's text that Markdown marked, in UTF-16 units from the paragraph's start.
    struct InlineMark: Equatable {
        var start: Int
        var length: Int
        var bold = false
        var italic = false
        var strikethrough = false
        /// The address, already checked by `NotesEdit.linkTarget`.
        var link: String?
    }

    /// Inline Markdown in `text`: the text without its marks, and what each mark covers in it. Code spans keep their
    /// text and lose their backticks; a backslash keeps the punctuation after it as text. A link whose address
    /// `format_text` would refuse (a relative path, another scheme) stays "text (url)". With `linksAsText`, every link
    /// is "text (url)" and no marks are kept, which is what a paragraph gets when its marks can't be applied.
    static func inlineMarkdown(_ text: String, linksAsText: Bool = false) -> (text: String, marks: [InlineMark]) {
        var parser = InlineParser(chars: Array(text), linksAsText: linksAsText)
        parser.parse(0 ..< parser.chars.count)
        return (parser.out, parser.marks)
    }

    private struct InlineParser {
        let chars: [Character]
        let linksAsText: Bool
        var out = ""
        var marks: [InlineMark] = []

        init(chars: [Character], linksAsText: Bool) {
            self.chars = chars
            self.linksAsText = linksAsText
        }

        private var offset: Int { out.utf16.count }

        mutating func parse(_ range: Range<Int>) {
            var i = range.lowerBound
            let end = range.upperBound
            while i < end {
                let c = chars[i]
                if c == "\\", i + 1 < end, chars[i + 1].isASCII, chars[i + 1].isPunctuation || chars[i + 1].isSymbol {
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "`", let close = first("`", from: i + 1, to: end) {
                    out += String(chars[(i + 1) ..< close])
                    i = close + 1
                    continue
                }
                if c == "[", let found = link(at: i, to: end) {
                    let (labelEnd, urlEnd) = found
                    let address = String(chars[(labelEnd + 2) ..< urlEnd])
                    let target = linksAsText ? nil : try? NotesEdit.linkTarget(address)
                    let start = offset
                    parse((i + 1) ..< labelEnd)
                    if offset == start {
                        // An empty label shows the address itself.
                        out += address
                    } else if target == nil {
                        out += " (\(address))"
                    }
                    if let target { record(from: start, link: target) }
                    i = urlEnd + 1
                    continue
                }
                if c == "*" || c == "_" || c == "~" {
                    var run = 0
                    while i + run < end, chars[i + run] == c { run += 1 }
                    if let next = emphasis(at: i, run: run, to: end) {
                        i = next
                    } else {
                        out += String(repeating: String(c), count: run)
                        i += run
                    }
                    continue
                }
                out.append(c)
                i += 1
            }
        }

        private func first(_ c: Character, from start: Int, to end: Int) -> Int? {
            (start ..< max(start, end)).first { chars[$0] == c }
        }

        private func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }

        /// The end of a link's label (its `]`) and of its address (its `)`), for a `[` at `i`. The address has no
        /// spaces; parentheses inside it must balance.
        private func link(at i: Int, to end: Int) -> (Int, Int)? {
            var depth = 0
            var j = i + 1
            while j < end {
                if chars[j] == "\\" {
                    j += 2
                    continue
                }
                if chars[j] == "`", let close = first("`", from: j + 1, to: end) {
                    j = close + 1
                    continue
                }
                if chars[j] == "[" {
                    depth += 1
                } else if chars[j] == "]" {
                    if depth == 0 { break }
                    depth -= 1
                }
                j += 1
            }
            guard j + 1 < end, chars[j] == "]", chars[j + 1] == "(" else { return nil }
            var k = j + 2
            var parens = 0
            while k < end {
                if chars[k].isWhitespace { return nil }
                if chars[k] == "(" {
                    parens += 1
                } else if chars[k] == ")" {
                    if parens == 0 { break }
                    parens -= 1
                }
                k += 1
            }
            guard k < end, k > j + 2 else { return nil }
            return (j, k)
        }

        /// Emphasis that opens with the run of `run` marks at `i`: where parsing goes on after it, or nil when the run
        /// is plain text (no closing run of the same length, a space after it, or `_` inside a word).
        private mutating func emphasis(at i: Int, run: Int, to end: Int) -> Int? {
            let c = chars[i]
            guard c == "~" ? run == 2 : run <= 3 else { return nil }
            guard i + run < end, !chars[i + run].isWhitespace else { return nil }
            if c == "_", i > 0, isWord(chars[i - 1]) { return nil }
            var j = i + run
            while j < end {
                if chars[j] == "\\" {
                    j += 2
                    continue
                }
                if chars[j] == "`", let close = first("`", from: j + 1, to: end) {
                    j = close + 1
                    continue
                }
                // A mark inside a link's address doesn't close anything.
                if chars[j] == "[", let found = link(at: j, to: end) {
                    j = found.1 + 1
                    continue
                }
                guard chars[j] == c else {
                    j += 1
                    continue
                }
                var length = 0
                while j + length < end, chars[j + length] == c { length += 1 }
                let closes =
                    length == run && !chars[j - 1].isWhitespace
                    && (c != "_" || j + length >= end || !isWord(chars[j + length]))
                if closes {
                    let start = offset
                    parse((i + run) ..< j)
                    if c == "~" {
                        record(from: start, strikethrough: true)
                    } else {
                        record(from: start, bold: run >= 2, italic: run != 2)
                    }
                    return j + length
                }
                j += length
            }
            return nil
        }

        private mutating func record(
            from start: Int,
            bold: Bool = false,
            italic: Bool = false,
            strikethrough: Bool = false,
            link: String? = nil
        ) {
            guard !linksAsText, offset > start else { return }
            marks.append(
                InlineMark(
                    start: start,
                    length: offset - start,
                    bold: bold,
                    italic: italic,
                    strikethrough: strikethrough,
                    link: link
                )
            )
        }
    }

    /// The `format_text` edits that put `marks` on paragraph `paragraph`, whose text is `text`: one per stretch, with
    /// every mark on that stretch. Each names its stretch by `find` and the `occurrence` that `notes_edit` counts to
    /// reach it (matches may overlap, as it counts them); a stretch that is the whole paragraph needs neither. Nil when
    /// a stretch can't be named that way.
    static func formatEdits(_ marks: [InlineMark], text: String, paragraph: Int) -> [[String: Any]]? {
        var stretches: [InlineMark] = []
        for mark in marks {
            if let index = stretches.firstIndex(where: { $0.start == mark.start && $0.length == mark.length }) {
                stretches[index].bold = stretches[index].bold || mark.bold
                stretches[index].italic = stretches[index].italic || mark.italic
                stretches[index].strikethrough = stretches[index].strikethrough || mark.strikethrough
                stretches[index].link = stretches[index].link ?? mark.link
            } else {
                stretches.append(mark)
            }
        }
        let units = text as NSString
        var edits: [[String: Any]] = []
        for stretch in stretches.sorted(by: { ($0.start, -$0.length) < ($1.start, -$1.length) }) {
            guard stretch.length > 0, stretch.start + stretch.length <= units.length else { return nil }
            var edit: [String: Any] = ["op": "format_text", "paragraph": ["index": paragraph]]
            if stretch.start != 0 || stretch.length != units.length {
                let find = units.substring(with: NSRange(location: stretch.start, length: stretch.length))
                guard find.utf16.count <= NotesEdit.maxFindLength,
                    let occurrence = occurrence(of: find, at: stretch.start, in: text)
                else { return nil }
                edit["find"] = find
                edit["occurrence"] = occurrence
            }
            if stretch.bold { edit["bold"] = true }
            if stretch.italic { edit["italic"] = true }
            if stretch.strikethrough { edit["strikethrough"] = true }
            if let link = stretch.link { edit["link"] = link }
            edits.append(edit)
        }
        return edits
    }

    /// Which match of `find` in `text` starts at `start` and covers exactly `find`, counted the way `notes_edit`
    /// resolves `format_text`'s `occurrence` (overlapping matches count), or nil when none does.
    static func occurrence(of find: String, at start: Int, in text: String) -> Int? {
        let units = text as NSString
        let length = (find as NSString).length
        var begin = 0
        var count = 0
        while begin < units.length {
            let match = units.range(
                of: find,
                options: [],
                range: NSRange(location: begin, length: units.length - begin)
            )
            guard match.location != NSNotFound, match.length > 0, match.location <= start else { return nil }
            count += 1
            if match.location == start { return match.length == length ? count : nil }
            begin = match.location + 1
        }
        return nil
    }
}
