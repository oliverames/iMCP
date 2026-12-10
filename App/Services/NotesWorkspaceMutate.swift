import Foundation
import JSONSchema
import MCP

// The journaled dispatcher behind `notes_mutate_workspace`, iMCP+'s native
// answer to the engine plugin's `workspace_mutate`
// (notesctl/mcp/plugin.py `_tool_workspace_mutate`): one allowlisted change
// runs at most once per operation ID, a retry with the same ID and change
// returns the recorded result, the same ID with a different change is
// refused, and a change that started without a recorded result is reported
// as in progress. The journal is kept like `NotesSavedSearchStore` keeps
// its file (Application Support JSON, 0700 folder, 0600 file, atomic
// writes), guarded by an in-process lock around each journal read and
// write; execution itself runs outside the lock, so a concurrent retry
// answers in-progress instead of waiting.
//
// Dispatch plans each engine change onto the native tool that does the same
// work, with the engine's argument spellings adapted (`note_uuid` to `id`,
// preview tools to `dryRun`, apply tools to `revisionBefore`, and so on).
// Every change in the engine's relay list (`changes` in
// `engines/assemble-notes.sh`, over `MUTATION_TOOLS` and the review tools in
// the plugin) plans onto a native tool, including the drawing and prune
// pairs (through `notes_edit`'s `insert_drawing` and `prune_table` object
// edits) and every reviewed `change` kind. A change with no native
// equivalent is refused before anything is journaled, with the engine's
// error shape; the remaining refusals are subforms no native tool can
// express: a whole-note highlight without `match`, an `add_table` without
// `rows` (an empty table), and an attach carrying `revision_before`.

// MARK: - Errors

/// A workspace change refused before it is journaled (or an unknown tool),
/// with the engine's error code.
struct WorkspaceMutateError: LocalizedError {
    let code: String
    let message: String

    var errorDescription: String? { message }
}

/// The engine-error result shape: status, code, and message.
func workspaceMutateErrorValue(code: String, message: String) -> Value {
    .object([
        "status": .string("error"),
        "code": .string(code),
        "message": .string(message),
    ])
}

// MARK: - The journal

/// One journaled operation: its digest, the change it names, when it
/// started, and its recorded result once it has one.
struct NotesWorkspaceJournalEntry: Equatable, Sendable {
    var operationID: String
    var digest: String
    var tool: String
    var started: Double
    var result: Value?
    var isError = false
}

/// What a journal begin decided.
enum NotesWorkspaceJournalBegin: Equatable, Sendable {
    /// No entry had this ID; one is now recorded without a result.
    case started
    /// This ID and change already have a recorded result to return.
    case replay(Value, isError: Bool)
    /// This ID was started for this change and has no result yet.
    case inProgress
    /// This ID was already used for a different change.
    case conflict
}

/// The operation journal, kept in one JSON file in iMCP's Application
/// Support folder, oldest entry first, at most 100 entries. A missing or
/// damaged file reads as an empty journal, as the plugin's reader does.
final class NotesWorkspaceJournalStore: @unchecked Sendable {
    /// The most operations kept, as the plugin keeps them.
    static let maximumEntries = 100

    /// The file the journal is kept in, in iMCP's own Application Support
    /// folder. The shared store holds the in-process lock for the process;
    /// a store built with its own file (in tests) locks its own calls.
    static var defaultFile: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP/NotesWorkspaceJournal.json")
    }

    /// The process-wide journal the workspace tool uses.
    static let shared = NotesWorkspaceJournalStore()

    let file: URL
    private let lock = NSLock()

    init(file: URL = NotesWorkspaceJournalStore.defaultFile) {
        self.file = file
    }

    /// Begins an operation: records it when the ID is new, and otherwise
    /// reports the recorded result, the in-progress state, or the conflict.
    func begin(operationID: String, digest: String, tool: String, started: Double) throws -> NotesWorkspaceJournalBegin
    {
        lock.lock()
        defer { lock.unlock() }
        var entries = load()
        if let previous = entries.first(where: { $0.operationID == operationID }) {
            guard previous.digest == digest else { return .conflict }
            if let result = previous.result {
                return .replay(result, isError: previous.isError)
            }
            return .inProgress
        }
        entries.append(
            NotesWorkspaceJournalEntry(
                operationID: operationID,
                digest: digest,
                tool: tool,
                started: started
            )
        )
        while entries.count > Self.maximumEntries {
            entries.removeFirst()
        }
        try persist(entries)
        return .started
    }

    /// Records an operation's result, when the entry still carries the
    /// digest it began with.
    func finish(operationID: String, digest: String, result: Value, isError: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = load()
        guard let index = entries.firstIndex(where: { $0.operationID == operationID }),
            entries[index].digest == digest
        else { return }
        entries[index].result = result
        entries[index].isError = isError
        try persist(entries)
    }

    /// Frees an operation ID whose change never ran (cancelled while
    /// queued), when the entry still carries its digest.
    func abandon(operationID: String, digest: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = load()
        entries.removeAll { $0.operationID == operationID && $0.digest == digest }
        try persist(entries)
    }

    /// Every journaled entry, oldest first (for tests and inspection).
    func entries() -> [NotesWorkspaceJournalEntry] {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    private struct FileShape: Codable {
        var entries: [EntryShape]
    }

    private struct EntryShape: Codable {
        var operationId: String
        var digest: String
        var tool: String
        var started: Double
        var result: Value?
        var isError: Bool?
    }

    private func load() -> [NotesWorkspaceJournalEntry] {
        guard let size = localStoreFileSize(file), size <= 16 * 1024 * 1024,
            let data = try? Data(contentsOf: file),
            let shape = try? JSONDecoder().decode(FileShape.self, from: data)
        else { return [] }
        return shape.entries.compactMap { entry in
            guard !entry.operationId.isEmpty, !entry.digest.isEmpty else { return nil }
            return NotesWorkspaceJournalEntry(
                operationID: entry.operationId,
                digest: entry.digest,
                tool: entry.tool,
                started: entry.started,
                result: entry.result,
                isError: entry.isError ?? false
            )
        }
    }

    /// Rewrites the file with `entries`, atomically, in a 0700 folder as a
    /// 0600 file, as the saved-search store persists.
    private func persist(_ entries: [NotesWorkspaceJournalEntry]) throws {
        let shape = FileShape(
            entries: entries.map { entry in
                EntryShape(
                    operationId: entry.operationID,
                    digest: entry.digest,
                    tool: entry.tool,
                    started: entry.started,
                    result: entry.result,
                    isError: entry.isError ? true : nil
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(shape)
        try writeAtomicallyPrivate(data, to: file)
    }
}

/// Whether an operation ID is 12 to 128 letters, digits, `-`, or `_`, as
/// the plugin requires.
func workspaceOperationIDIsValid(_ operationID: String) -> Bool {
    guard (12 ... 128).contains(operationID.count) else { return false }
    return operationID.unicodeScalars.allSatisfy { scalar in
        switch scalar.value {
        case 65 ... 90, 97 ... 122, 48 ... 57, 45, 95: return true
        default: return false
        }
    }
}

/// The digest of one change: SHA-256 of the canonical JSON of its tool and
/// arguments, as the plugin digests them (the tool name as the dispatcher
/// canonicalizes it, so the engine's and iMCP's spellings of one change
/// digest alike).
func workspaceOperationDigest(tool: String, arguments: [String: Value]) -> String {
    let value = Value.object([
        "tool": .string(tool),
        "arguments": .object(arguments),
    ])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(value) else { return "" }
    return sha256Hex(data)
}

// MARK: - Change names and dispatch plans

/// The changes the workspace may run, by every name a caller may use: the
/// engine plugin's `notesctl_*` names and iMCP's renamed `notes_*` names
/// (the relay list in `engines/assemble-notes.sh`, which adds the reviewed
/// change, drawing, table-row, prune, and attach-preview tools).
let workspaceMutateToolNames: [String: String] = [
    "notesctl_create": "notes_create_from_blocks",
    "notes_create_from_blocks": "notes_create_from_blocks",
    "notesctl_import_markdown": "notes_import_markdown",
    "notes_import_markdown": "notes_import_markdown",
    "notesctl_preview_edit": "notes_preview_edit",
    "notes_preview_edit": "notes_preview_edit",
    "notesctl_apply_edit": "notes_apply_edit",
    "notes_apply_edit": "notes_apply_edit",
    "notesctl_preview_add_content": "notes_preview_add_content",
    "notes_preview_add_content": "notes_preview_add_content",
    "notesctl_add_content": "notes_add_content",
    "notes_add_content": "notes_add_content",
    "notesctl_check": "notes_check",
    "notes_check": "notes_check",
    "notesctl_uncheck": "notes_uncheck",
    "notes_uncheck": "notes_uncheck",
    "notesctl_checklist_add": "notes_checklist_add",
    "notes_checklist_add": "notes_checklist_add",
    "notesctl_pin": "notes_pin_by_uuid",
    "notes_pin_by_uuid": "notes_pin_by_uuid",
    "notesctl_unpin": "notes_unpin",
    "notes_unpin": "notes_unpin",
    "notesctl_add_tags": "notes_add_tags",
    "notes_add_tags": "notes_add_tags",
    "notesctl_remove_tags": "notes_remove_tags",
    "notes_remove_tags": "notes_remove_tags",
    "notesctl_move": "notes_move_reviewed",
    "notes_move_reviewed": "notes_move_reviewed",
    "notesctl_mkfolder": "notes_mkfolder",
    "notes_mkfolder": "notes_mkfolder",
    "notesctl_preview_trash": "notes_preview_trash",
    "notes_preview_trash": "notes_preview_trash",
    "notesctl_trash": "notes_trash",
    "notes_trash": "notes_trash",
    "notesctl_preview_batch": "notes_preview_batch",
    "notes_preview_batch": "notes_preview_batch",
    "notesctl_apply_batch": "notes_apply_batch",
    "notes_apply_batch": "notes_apply_batch",
    "notesctl_attach_file": "notes_attach_file",
    "notes_attach_file": "notes_attach_file",
    "notesctl_preview_attach_file": "notes_preview_attach_file",
    "notes_preview_attach_file": "notes_preview_attach_file",
    "notesctl_preview_change": "notes_preview_change",
    "notes_preview_change": "notes_preview_change",
    "notesctl_apply_change": "notes_apply_change",
    "notes_apply_change": "notes_apply_change",
    "notesctl_preview_drawing": "notes_preview_drawing",
    "notes_preview_drawing": "notes_preview_drawing",
    "notesctl_apply_drawing": "notes_apply_drawing",
    "notes_apply_drawing": "notes_apply_drawing",
    "notesctl_preview_delete_table_row": "notes_preview_delete_table_row",
    "notes_preview_delete_table_row": "notes_preview_delete_table_row",
    "notesctl_apply_delete_table_row": "notes_apply_delete_table_row",
    "notes_apply_delete_table_row": "notes_apply_delete_table_row",
    "notesctl_preview_prune_table": "notes_preview_prune_table",
    "notes_preview_prune_table": "notes_preview_prune_table",
    "notesctl_apply_prune_table": "notes_apply_prune_table",
    "notes_apply_prune_table": "notes_apply_prune_table",
]

/// The canonical change names a caller may pass as `tool`.
let workspaceMutateCanonicalTools: [String] = [
    "notes_add_content", "notes_add_tags", "notes_apply_batch", "notes_apply_change",
    "notes_apply_delete_table_row", "notes_apply_drawing", "notes_apply_edit",
    "notes_apply_prune_table", "notes_attach_file", "notes_check", "notes_checklist_add",
    "notes_create_from_blocks", "notes_import_markdown", "notes_mkfolder", "notes_move_reviewed",
    "notes_pin_by_uuid", "notes_preview_add_content", "notes_preview_attach_file",
    "notes_preview_batch", "notes_preview_change", "notes_preview_delete_table_row",
    "notes_preview_drawing", "notes_preview_edit", "notes_preview_prune_table",
    "notes_preview_trash", "notes_remove_tags", "notes_trash", "notes_uncheck", "notes_unpin",
]

/// One planned change: the native tool that makes it, and its arguments in
/// the native tool's own spellings.
struct WorkspaceMutatePlan: Equatable, Sendable {
    var tool: String
    var arguments: [String: Value]
    /// For a check-by-match change, the engine's match text. The native
    /// checklist set takes exact item text while the engine's match prefers
    /// an exact (case-insensitive) item and otherwise needs exactly one
    /// item containing the text, so the dispatcher resolves the match to an
    /// item index through a `notes_checklist` get before it calls the set;
    /// `arguments` then carry `text` only until that resolution replaces it
    /// with `index`. The direct `notes_checklist` tool keeps its documented
    /// exact-text behavior for its own callers.
    var checklistMatch: String? = nil
    /// For a check-by-index change, the item index. The dispatcher bounds-checks
    /// it through a `notes_checklist` get before the set (for previews and
    /// applies alike), so an out-of-range index refuses up front, as the
    /// engine's preview refuses it, rather than at the writing call.
    var checklistIndex: Int? = nil
    /// For a batch preview, the folder each note was supplied in. The native
    /// batch dry runs stamp the folder each note is in now; the dispatcher
    /// refuses (per item, as the engine's preview refuses per note) any item
    /// whose stamped folder is provably not the supplied one.
    var batchFolderGuards: [WorkspaceBatchFolderGuard] = []
}

/// One batch-preview note and the folder the caller supplied for it.
struct WorkspaceBatchFolderGuard: Equatable, Sendable {
    var identifier: String
    var folderIdentifier: String
}

private func workspaceMutateInvalid(_ message: String) -> WorkspaceMutateError {
    WorkspaceMutateError(code: "invalid_argument", message: message)
}

private func workspaceMutateUnsupported(_ message: String) -> WorkspaceMutateError {
    WorkspaceMutateError(code: "unsupported_change", message: message)
}

/// A string under any of its spellings. Present but not a string refuses, and
/// two spellings carrying different values refuse: silently taking the first
/// (or treating a wrong-typed value as absent) once planned a real move for
/// a call that meant to preview. A null value counts as absent.
private func workspaceArgString(_ arguments: [String: Value], _ keys: [String]) throws -> String? {
    var agreed: String?
    for key in keys {
        guard let raw = arguments[key], !raw.isNull else { continue }
        guard let value = raw.stringValue else {
            throw workspaceMutateInvalid("\(key) must be a string")
        }
        if let agreed, agreed != value {
            throw workspaceMutateInvalid("Pass \(keys.joined(separator: " or ")), not both.")
        }
        agreed = value
    }
    return agreed
}

private func workspaceArgBool(_ arguments: [String: Value], _ keys: [String]) throws -> Bool? {
    var agreed: Bool?
    for key in keys {
        guard let raw = arguments[key], !raw.isNull else { continue }
        guard let value = raw.boolValue else {
            throw workspaceMutateInvalid("\(key) must be true or false")
        }
        if let agreed, agreed != value {
            throw workspaceMutateInvalid("Pass \(keys.joined(separator: " or ")), not both.")
        }
        agreed = value
    }
    return agreed
}

/// The lenient bool read, for write classification only: it must never throw,
/// and a wrong-typed or disagreeing value simply does not count as a preview.
private func workspaceArgBoolLenient(_ arguments: [String: Value], _ keys: [String]) -> Bool? {
    for key in keys {
        if let value = arguments[key]?.boolValue { return value }
    }
    return nil
}

/// The note a guarded change names (`note_uuid` in the engine's spellings).
private func workspaceGuardedNote(_ arguments: [String: Value]) throws -> (id: String, folder: String) {
    guard let id = try workspaceArgString(arguments, ["note_uuid", "note_id", "id"]), !id.isEmpty else {
        throw workspaceMutateInvalid("note_uuid is required")
    }
    guard let folder = try workspaceArgString(arguments, ["folder_identifier", "folderIdentifier"]),
        !folder.isEmpty
    else {
        throw workspaceMutateInvalid("folder_identifier is required")
    }
    return (id, folder)
}

private func workspaceRequiredString(
    _ arguments: [String: Value],
    _ keys: [String],
    _ message: String
) throws -> String {
    guard let value = try workspaceArgString(arguments, keys), !value.isEmpty else {
        throw workspaceMutateInvalid(message)
    }
    return value
}

private func workspaceRequiredArray(
    _ arguments: [String: Value],
    _ key: String,
    _ message: String
) throws -> [Value] {
    guard let value = arguments[key]?.arrayValue else {
        throw workspaceMutateInvalid(message)
    }
    return value
}

/// Whether a change object carries the key with a non-null value, as the
/// engine's builders test presence.
private func workspaceChangeHas(_ change: [String: Value], _ key: String) -> Bool {
    guard let value = change[key] else { return false }
    return !value.isNull
}

/// Refuses a reviewed-change key the kind does not take, as the engine's
/// checked-change builder refuses it before anything is journaled.
private func workspaceRefuseUnknownChangeKeys(
    _ change: [String: Value],
    allowed: Set<String>,
    kind: String
) throws {
    if let unknown = change.keys.filter({ !allowed.contains($0) }).sorted().first {
        let allowedText = allowed.sorted().joined(separator: ", ")
        throw workspaceMutateInvalid(
            allowedText.isEmpty
                ? "change.\(unknown) isn't a key of \(kind)"
                : "change.\(unknown) isn't a key of \(kind). Allowed: \(allowedText)"
        )
    }
}

/// A required non-empty string of a reviewed change, as the engine's
/// `_text` reads it (a string that is blank after trimming refuses).
private func workspaceChangeRequiredText(
    _ change: [String: Value],
    _ key: String,
    kind: String
) throws -> String {
    guard let value = change[key]?.stringValue,
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        throw workspaceMutateInvalid("change.\(key) must be a non-empty string for a \(kind) change")
    }
    return value
}

/// A reviewed-change flag, refused when it was given as something else, as
/// the engine's `_flag` refuses it.
private func workspaceChangeFlag(
    _ change: [String: Value],
    _ key: String,
    kind: String
) throws -> Bool? {
    guard workspaceChangeHas(change, key) else { return nil }
    guard let value = change[key]?.boolValue else {
        throw workspaceMutateInvalid("change.\(key) must be true or false for a \(kind) change")
    }
    return value
}

/// Plans one canonical change onto its native tool and arguments. Throws
/// the engine-shaped refusal (before anything is journaled) when the
/// change has no native equivalent (a whole-note highlight, an empty
/// `add_table`, an attach carrying a revision token) or when the check is
/// structural and needs no note (an unknown reviewed-change key, a link
/// mode without its keys, both of a check's index and match). Deeper
/// argument rules stay with the native tool's own builder, whose refusal
/// the dispatcher then journals as the change's recorded result.
func workspaceMutatePlan(tool: String, arguments: [String: Value]) throws -> WorkspaceMutatePlan {
    switch tool {
    case "notes_create_from_blocks":
        let title = try workspaceRequiredString(arguments, ["title"], "title is required")
        let blocks = try workspaceRequiredArray(arguments, "blocks", "blocks is required")
        var native: [String: Value] = ["title": .string(title), "blocks": .array(blocks)]
        if let folder = try workspaceArgString(arguments, ["folder"]) { native["folder"] = .string(folder) }
        if let account = try workspaceArgString(arguments, ["account"]) { native["account"] = .string(account) }
        return WorkspaceMutatePlan(tool: "notes_create_markdown", arguments: native)

    case "notes_import_markdown":
        let markdown = try workspaceRequiredString(arguments, ["markdown"], "markdown is required")
        let title = try workspaceRequiredString(arguments, ["title"], "title is required")
        var native: [String: Value] = ["markdown": .string(markdown), "title": .string(title)]
        if let folder = try workspaceArgString(arguments, ["folder"]) { native["folder"] = .string(folder) }
        return WorkspaceMutatePlan(tool: "notes_create_markdown", arguments: native)

    case "notes_move_reviewed":
        guard let id = try workspaceArgString(arguments, ["note_id", "note_uuid", "id"]), !id.isEmpty else {
            throw workspaceMutateInvalid("note_id is required")
        }
        let folder = try workspaceRequiredString(arguments, ["folder"], "folder is required")
        var native: [String: Value] = ["id": .string(id), "folder": .string(folder)]
        if let guardFolder = try workspaceArgString(arguments, ["folder_identifier", "folderIdentifier"]) {
            native["folderIdentifier"] = .string(guardFolder)
        }
        if let dryRun = try workspaceArgBool(arguments, ["dry_run", "dryRun"]) { native["dryRun"] = .bool(dryRun) }
        if let revision = try workspaceArgString(arguments, ["revision_before", "revisionBefore"]) {
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_move", arguments: native)

    case "notes_mkfolder":
        let name = try workspaceRequiredString(arguments, ["name"], "name is required")
        var native: [String: Value] = ["name": .string(name)]
        if let parent = try workspaceArgString(arguments, ["parent"]) { native["parent"] = .string(parent) }
        if let account = try workspaceArgString(arguments, ["account"]) { native["account"] = .string(account) }
        return WorkspaceMutatePlan(tool: "notes_create_folder", arguments: native)

    case "notes_add_tags", "notes_remove_tags":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let tags = try workspaceRequiredArray(arguments, "tags", "tags is required")
        let action = tool == "notes_add_tags" ? "add" : "remove"
        return WorkspaceMutatePlan(
            tool: "notes_native_tags",
            arguments: [
                "action": .string(action), "id": .string(id), "tags": .array(tags),
                "folderIdentifier": .string(folder),
            ]
        )

    case "notes_checklist_add":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let items = try workspaceRequiredArray(arguments, "items", "items is required")
        var native: [String: Value] = [
            "action": .string("add"), "id": .string(id), "items": .array(items),
            "folderIdentifier": .string(folder),
        ]
        if let checked = try workspaceArgBool(arguments, ["checked"]) { native["done"] = .bool(checked) }
        return WorkspaceMutatePlan(tool: "notes_checklist", arguments: native)

    case "notes_check", "notes_uncheck":
        let (id, folder) = try workspaceGuardedNote(arguments)
        var native: [String: Value] = [
            "action": .string("set"), "id": .string(id),
            "done": .bool(tool == "notes_check"),
            "folderIdentifier": .string(folder),
        ]
        var match: String?
        var indexValue: Int?
        if let index = arguments["index"]?.intValue {
            native["index"] = .int(index)
            indexValue = index
        } else if let text = arguments["match"]?.stringValue {
            // The engine's match prefers an exact item and otherwise finds
            // the one item containing the text; the dispatcher resolves it
            // to an index (see `checklistMatch`) rather than widening the
            // native set's exact-text rule for direct callers.
            native["text"] = .string(text)
            match = text
        } else {
            throw workspaceMutateInvalid("index or match is required")
        }
        return WorkspaceMutatePlan(
            tool: "notes_checklist",
            arguments: native,
            checklistMatch: match,
            checklistIndex: indexValue
        )

    case "notes_pin_by_uuid", "notes_unpin":
        let (id, folder) = try workspaceGuardedNote(arguments)
        return WorkspaceMutatePlan(
            tool: "notes_pin",
            arguments: [
                "id": .string(id), "pinned": .bool(tool == "notes_pin_by_uuid"),
                "folderIdentifier": .string(folder),
            ]
        )

    case "notes_preview_trash":
        let (id, folder) = try workspaceGuardedNote(arguments)
        return WorkspaceMutatePlan(
            tool: "notes_delete",
            arguments: ["id": .string(id), "folderIdentifier": .string(folder), "dryRun": .bool(true)]
        )

    case "notes_trash":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let revision = try workspaceRequiredString(
            arguments,
            ["revision_before", "revisionBefore"],
            "revision_before is required"
        )
        return WorkspaceMutatePlan(
            tool: "notes_delete",
            arguments: ["id": .string(id), "folderIdentifier": .string(folder), "revisionBefore": .string(revision)]
        )

    case "notes_preview_edit":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let operations = try workspaceRequiredArray(arguments, "operations", "operations is required")
        return WorkspaceMutatePlan(
            tool: "notes_edit",
            arguments: [
                "id": .string(id), "folderIdentifier": .string(folder),
                "operations": .array(operations), "dryRun": .bool(true),
            ]
        )

    case "notes_apply_edit":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let operations = try workspaceRequiredArray(arguments, "operations", "operations is required")
        let revision = try workspaceRequiredString(
            arguments,
            ["revision_before", "revisionBefore"],
            "revision_before is required"
        )
        return WorkspaceMutatePlan(
            tool: "notes_edit",
            arguments: [
                "id": .string(id), "folderIdentifier": .string(folder),
                "operations": .array(operations), "revisionBefore": .string(revision),
            ]
        )

    case "notes_preview_add_content", "notes_add_content":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let position = try workspaceRequiredString(arguments, ["position"], "position is required")
        let blocks = try workspaceRequiredArray(arguments, "blocks", "blocks is required")
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "position": .string(position), "blocks": .array(blocks),
        ]
        if let preserve = try workspaceArgBool(arguments, ["preserve_attachments", "preserveAttachments"]) {
            native["preserveAttachments"] = .bool(preserve)
        }
        if tool == "notes_preview_add_content" {
            native["dryRun"] = .bool(true)
        } else {
            let revision = try workspaceRequiredString(
                arguments,
                ["revision_before", "revisionBefore"],
                "revision_before is required"
            )
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_append_rich", arguments: native)

    case "notes_preview_attach_file", "notes_attach_file":
        let (id, folder) = try workspaceGuardedNote(arguments)
        if arguments["mac_path"] != nil || arguments["macPath"] != nil {
            throw WorkspaceMutateError(
                code: "mac_path_refused",
                message: "The workspace attaches uploaded bytes only; mac_path is refused"
            )
        }
        guard let data = try workspaceArgString(arguments, ["data_base64", "dataBase64"]),
            let filename = try workspaceArgString(arguments, ["filename"]), !filename.isEmpty
        else {
            throw workspaceMutateInvalid("Attach a file with data_base64 and filename")
        }
        let attachRevision = try workspaceArgString(arguments, ["revision_before", "revisionBefore"])
        if tool == "notes_attach_file", attachRevision != nil {
            throw workspaceMutateUnsupported(
                "notes_attach_file with revision_before is not supported through the workspace dispatcher: "
                    + "the native attach (notes_add_attachment) previews with a sha256 and size, not a revision "
                    + "token, and guards only by folder. Attach without revision_before, or call notes_add_attachment directly."
            )
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "dataBase64": .string(data), "filename": .string(filename),
        ]
        if let uti = try workspaceArgString(arguments, ["uti"]) { native["uti"] = .string(uti) }
        if tool == "notes_preview_attach_file" { native["dryRun"] = .bool(true) }
        return WorkspaceMutatePlan(tool: "notes_add_attachment", arguments: native)

    case "notes_preview_batch":
        let operation = try workspaceRequiredString(arguments, ["operation"], "operation is required")
        let notes = try workspaceRequiredArray(arguments, "notes", "notes is required")
        var ids: [Value] = []
        var guards: [WorkspaceBatchFolderGuard] = []
        for note in notes {
            guard let object = note.objectValue,
                let identifier = object["identifier"]?.stringValue, !identifier.isEmpty,
                let folderIdentifier = object["folderIdentifier"]?.stringValue, !folderIdentifier.isEmpty
            else {
                throw workspaceMutateInvalid("each note needs identifier and folderIdentifier")
            }
            ids.append(.string(identifier))
            guards.append(
                WorkspaceBatchFolderGuard(identifier: identifier, folderIdentifier: folderIdentifier)
            )
        }
        // The supplied per-note folders ride along as `batchFolderGuards`:
        // the native batch preview stamps the folder each note is in now
        // and cannot take the caller's guard, so the dispatcher validates
        // the supplied folders against those stamps after the dry run,
        // per item, as the engine's preview refuses per note.
        switch operation {
        case "trash":
            return WorkspaceMutatePlan(
                tool: "notes_batch_delete",
                arguments: ["ids": .array(ids), "dryRun": .bool(true)],
                batchFolderGuards: guards
            )
        case "move":
            let folder = try workspaceRequiredString(arguments, ["folder"], "folder is required for a move")
            return WorkspaceMutatePlan(
                tool: "notes_batch_move",
                arguments: ["ids": .array(ids), "folder": .string(folder), "dryRun": .bool(true)],
                batchFolderGuards: guards
            )
        default:
            throw workspaceMutateInvalid("operation must be move or trash")
        }

    case "notes_apply_batch":
        let operation = try workspaceRequiredString(arguments, ["operation"], "operation is required")
        let items = try workspaceRequiredArray(arguments, "items", "items is required")
        for item in items {
            guard let object = item.objectValue,
                object["identifier"]?.stringValue != nil,
                object["ifRevision"]?.stringValue != nil,
                object["ifFolderIdentifier"]?.stringValue != nil
            else {
                throw workspaceMutateInvalid("each item needs identifier, ifRevision, and ifFolderIdentifier")
            }
        }
        switch operation {
        case "trash":
            return WorkspaceMutatePlan(tool: "notes_batch_delete", arguments: ["items": .array(items)])
        case "move":
            let folder = try workspaceRequiredString(arguments, ["folder"], "folder is required for a move")
            return WorkspaceMutatePlan(
                tool: "notes_batch_move",
                arguments: ["items": .array(items), "folder": .string(folder)]
            )
        default:
            throw workspaceMutateInvalid("operation must be move or trash")
        }

    case "notes_preview_delete_table_row", "notes_apply_delete_table_row":
        let (id, folder) = try workspaceGuardedNote(arguments)
        let table = try workspaceRequiredString(arguments, ["table_attachment"], "table_attachment is required")
        let key = try workspaceRequiredString(arguments, ["key"], "key is required")
        guard let value = arguments["value"]?.stringValue else {
            throw workspaceMutateInvalid("value is required")
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "edits": .array([
                .object([
                    "op": .string("delete_row"), "attachment": .string(table),
                    "key": .string(key), "value": .string(value),
                ])
            ]),
        ]
        if tool == "notes_preview_delete_table_row" {
            native["dryRun"] = .bool(true)
        } else {
            let revision = try workspaceRequiredString(
                arguments,
                ["revision_before", "revisionBefore"],
                "revision_before is required"
            )
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_edit", arguments: native)

    case "notes_preview_change", "notes_apply_change":
        return try workspaceChangePlan(tool: tool, arguments: arguments)

    case "notes_preview_drawing", "notes_apply_drawing":
        // The engine's drawing pair is `notes_edit`'s `insert_drawing` object
        // edit: a preview runs it with `dryRun`, which checks the drawing
        // (SVG analysis included) and mints a token binding a digest of the
        // normalized drawing, and an apply passes that token back as
        // `revisionBefore`, so a different drawing under the same token is
        // refused by `notes_edit` itself.
        let (id, folder) = try workspaceGuardedNote(arguments)
        let hasSVG = workspaceChangeHas(arguments, "svg")
        let hasDrawing = workspaceChangeHas(arguments, "drawing")
        guard hasSVG != hasDrawing else {
            throw workspaceMutateInvalid("Pass exactly one of svg and drawing")
        }
        var edit: [String: Value] = ["op": .string("insert_drawing")]
        if hasDrawing {
            guard arguments["allow_svg_loss"] == nil, arguments["svg_analysis_digest"] == nil else {
                throw workspaceMutateInvalid("allow_svg_loss and svg_analysis_digest go with svg only")
            }
            guard let drawing = arguments["drawing"]?.objectValue else {
                throw workspaceMutateInvalid("drawing must be an object with strokes, shapes, or both")
            }
            edit["drawing"] = .object(drawing)
        } else {
            guard let svg = arguments["svg"]?.stringValue, !svg.isEmpty else {
                throw workspaceMutateInvalid("svg is required")
            }
            edit["svg"] = .string(svg)
            if let losses = arguments["allow_svg_loss"]?.arrayValue {
                edit["allow_svg_loss"] = .array(losses)
            } else if arguments["allow_svg_loss"] != nil {
                throw workspaceMutateInvalid("allow_svg_loss must be an array of loss modes")
            }
            if let digest = try workspaceArgString(arguments, ["svg_analysis_digest"]) {
                edit["svg_analysis_digest"] = .string(digest)
            } else if tool == "notes_apply_drawing" {
                // As the engine's drawing builder refuses before the apply:
                // an SVG apply needs the preview's analysis digest.
                throw workspaceMutateInvalid(
                    "Pass the analysisDigest from the preview as svg_analysis_digest"
                )
            }
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "edits": .array([.object(edit)]),
        ]
        if tool == "notes_preview_drawing" {
            native["dryRun"] = .bool(true)
        } else {
            let revision = try workspaceRequiredString(
                arguments,
                ["revision_before", "revisionBefore"],
                "revision_before is required"
            )
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_edit", arguments: native)

    case "notes_preview_prune_table", "notes_apply_prune_table":
        // The engine's prune pair is `notes_edit`'s `prune_table` object
        // edit: its preview token binds the same five inputs the engine's
        // combined revisionBefore folds together (the revision, the body
        // digest, the attachment snapshot digest, and each table's
        // digest), and the apply rechecks all five before tombstoning.
        let (id, folder) = try workspaceGuardedNote(arguments)
        let orphan = try workspaceRequiredString(
            arguments,
            ["orphan_attachment", "orphanAttachment"],
            "orphan_attachment is required"
        )
        let visible = try workspaceRequiredString(
            arguments,
            ["visible_table", "visibleTable"],
            "visible_table is required"
        )
        guard orphan.caseInsensitiveCompare(visible) != .orderedSame else {
            throw workspaceMutateInvalid(
                "prune_table needs two different tables: orphan_attachment and visible_table"
            )
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "edits": .array([
                .object([
                    "op": .string("prune_table"),
                    "orphan_attachment": .string(orphan),
                    "visible_table": .string(visible),
                ])
            ]),
        ]
        if tool == "notes_preview_prune_table" {
            native["dryRun"] = .bool(true)
        } else {
            let revision = try workspaceRequiredString(
                arguments,
                ["revision_before", "revisionBefore"],
                "revision_before is required"
            )
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_edit", arguments: native)

    default:
        throw WorkspaceMutateError(code: "tool_not_allowed", message: "\(tool) is not a workspace change")
    }
}

/// The reviewed-change kinds, in the engine's order.
let workspaceChangeKinds: [String] = [
    "edit", "highlight", "add_table", "link", "link_card", "section_link",
    "checklist_add", "check", "uncheck", "add_tags", "remove_tags", "pin", "unpin",
]

/// One scalar table cell as text, as the engine's row normalization turns
/// scalar cells into their text (null becomes empty). Arrays and objects
/// are refused, as they are there.
private func workspaceTableCellText(_ value: Value, kind: String) throws -> String {
    switch value {
    case .string(let text): return text
    case .int(let number): return String(number)
    case .double(let number):
        // Python's str() spells a float 2.0 as "2.0"; Swift's description agrees.
        return "\(number)"
    case .bool(let flag): return flag ? "True" : "False"
    case .null: return ""
    default:
        throw workspaceMutateInvalid("change.rows cells must be scalar values for a \(kind) change")
    }
}

/// Plans a reviewed `change`: every kind onto the native tool whose dry run
/// mints a `revisionBefore` and whose apply takes it back — `notes_edit`
/// for edit and highlight, `notes_table` for add_table, `notes_link` for
/// the link kinds, `notes_checklist` for the checklist kinds,
/// `notes_native_tags` for tags, and `notes_pin` for pin. Structural rules
/// the engine's builder checks without a note (the change's keys, a link
/// mode's exact keys, a check's exactly one of index and match, an
/// add_table's row shape) refuse here, before anything is journaled; rules
/// that need the note are the native preview's to refuse before it mints a
/// token (an after-match paragraph or heading that is not there or is
/// ambiguous, a missing checklist item, a section link's missing target or
/// folder mismatch), as the engine's previews refuse them up front.
private func workspaceChangePlan(tool: String, arguments: [String: Value]) throws -> WorkspaceMutatePlan {
    let (id, folder) = try workspaceGuardedNote(arguments)
    guard let kind = try workspaceArgString(arguments, ["kind"]), !kind.isEmpty else {
        throw workspaceMutateInvalid("kind is required")
    }
    guard let change = arguments["change"]?.objectValue else {
        throw workspaceMutateInvalid("change must be an object")
    }
    let isPreview = tool == "notes_preview_change"
    var revision: String?
    if !isPreview {
        revision = try workspaceRequiredString(
            arguments,
            ["revision_before", "revisionBefore"],
            "revision_before is required"
        )
    }
    func planned(
        _ nativeTool: String,
        _ args: [String: Value],
        checklistMatch: String? = nil,
        checklistIndex: Int? = nil
    )
        -> WorkspaceMutatePlan
    {
        var native = args
        native["id"] = .string(id)
        native["folderIdentifier"] = .string(folder)
        if isPreview {
            native["dryRun"] = .bool(true)
        } else if let revision {
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(
            tool: nativeTool,
            arguments: native,
            checklistMatch: checklistMatch,
            checklistIndex: checklistIndex
        )
    }
    switch kind {
    case "edit":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["operations"], kind: kind)
        guard let operations = change["operations"]?.arrayValue else {
            throw workspaceMutateInvalid("change.operations is required for an edit change")
        }
        return planned("notes_edit", ["operations": .array(operations)])
    case "highlight":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["color", "match"], kind: kind)
        guard let color = change["color"]?.stringValue else {
            throw workspaceMutateInvalid("change.color is required for a highlight change")
        }
        guard ["Purple", "Pink", "Orange", "Mint", "Blue"].contains(color) else {
            throw workspaceMutateInvalid(
                "change.color must be one of: Purple, Pink, Orange, Mint, Blue"
            )
        }
        guard let match = change["match"]?.stringValue, !match.isEmpty else {
            // The engine highlights the whole note when match is omitted;
            // notes_edit formats one named stretch, so that subform has no
            // native equivalent.
            throw workspaceMutateUnsupported(
                "a highlight change without match is not supported through the workspace dispatcher: "
                    + "notes_edit highlights one named stretch of text. Pass match, or use notes_edit directly."
            )
        }
        return planned(
            "notes_edit",
            [
                "edits": .array([
                    .object([
                        "op": .string("format_text"),
                        "paragraph": .object(["containing": .string(match)]),
                        "find": .string(match),
                        "highlight": .string(color),
                    ])
                ])
            ]
        )
    case "add_table":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["rows"], kind: kind)
        guard workspaceChangeHas(change, "rows") else {
            // The engine adds an empty default-sized table; the native
            // table create builds its table from the rows' text, so an
            // empty table cannot be expressed through it.
            throw workspaceMutateUnsupported(
                "an add_table change without rows is not supported through the workspace dispatcher: "
                    + "the native table create (notes_table) needs the rows it builds the table from. "
                    + "Pass rows, or create the table with notes_table directly."
            )
        }
        guard let rawRows = change["rows"]?.arrayValue, !rawRows.isEmpty else {
            throw workspaceMutateInvalid("change.rows must be a non-empty list of lists for an add_table change")
        }
        let rows: [Value] = try rawRows.map { row in
            guard let cells = row.arrayValue else {
                throw workspaceMutateInvalid("change.rows must be a non-empty list of lists for an add_table change")
            }
            return .array(try cells.map { try workspaceTableCellText($0, kind: kind) }.map { Value.string($0) })
        }
        // The row shape is checked here, before anything is journaled, with the
        // native table builder's own rules (at most 1000 rows of at most 100
        // cells, every row the same length, one-line cells of at most 2000
        // characters), as the engine's builder refuses a ragged or oversized
        // table up front. The builder refuses again at the dry run.
        let rowTexts: [[String]] = rows.map { row in
            (row.arrayValue ?? []).compactMap { $0.stringValue }
        }
        do {
            _ = try NotesPrivate.tableRows(["rows": rowTexts.map { $0 as [Any] } as [Any]])
        } catch let error as NotesPrivate.Failure {
            throw workspaceMutateInvalid(error.message)
        }
        return planned("notes_table", ["action": .string("create"), "rows": .array(rows)])
    case "link":
        try workspaceRefuseUnknownChangeKeys(
            change,
            allowed: ["mode", "url", "text", "target_note_uuid", "after_match"],
            kind: kind
        )
        guard let mode = change["mode"]?.stringValue, ["url", "text", "note"].contains(mode) else {
            throw workspaceMutateInvalid("change.mode must be url, text, or note")
        }
        let needed: Set<String> = mode == "note" ? ["target_note_uuid"] : (mode == "text" ? ["url", "text"] : ["url"])
        let given = Set(["url", "text", "target_note_uuid"]).filter { workspaceChangeHas(change, $0) }
        guard Set(given) == needed else {
            throw workspaceMutateInvalid(
                "link mode \(mode) takes exactly: \(needed.sorted().joined(separator: ", "))"
            )
        }
        let afterMatch =
            workspaceChangeHas(change, "after_match")
            ? try workspaceChangeRequiredText(change, "after_match", kind: kind)
            : nil
        switch mode {
        case "note":
            var args: [String: Value] = [
                "action": .string("insert"),
                "target": .string(try workspaceChangeRequiredText(change, "target_note_uuid", kind: kind)),
            ]
            if let afterMatch { args["afterMatch"] = .string(afterMatch) }
            return planned("notes_link", args)
        case "text":
            var args: [String: Value] = [
                "action": .string("insert_url"),
                "url": .string(try workspaceChangeRequiredText(change, "url", kind: kind)),
                "card": .bool(false),
                "label": .string(try workspaceChangeRequiredText(change, "text", kind: kind)),
            ]
            if let afterMatch { args["afterMatch"] = .string(afterMatch) }
            return planned("notes_link", args)
        default:
            var args: [String: Value] = [
                "action": .string("insert_url"),
                "url": .string(try workspaceChangeRequiredText(change, "url", kind: kind)),
                "card": .bool(false),
            ]
            if let afterMatch { args["afterMatch"] = .string(afterMatch) }
            return planned("notes_link", args)
        }
    case "link_card":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["url"], kind: kind)
        let url = try workspaceChangeRequiredText(change, "url", kind: kind)
        guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") else {
            throw workspaceMutateInvalid("change.url must be an http or https URL")
        }
        return planned(
            "notes_link",
            ["action": .string("insert_url"), "url": .string(url), "card": .bool(true)]
        )
    case "section_link":
        try workspaceRefuseUnknownChangeKeys(
            change,
            allowed: [
                "target_note_uuid", "target_folder_identifier", "heading", "paragraph_id",
                "position", "clear_existing_section_links",
            ],
            kind: kind
        )
        guard !(workspaceChangeHas(change, "heading") && workspaceChangeHas(change, "paragraph_id")) else {
            throw workspaceMutateInvalid("section_link takes heading or paragraph_id, not both")
        }
        var args: [String: Value] = ["action": .string("insert_section")]
        if workspaceChangeHas(change, "heading") {
            args["heading"] = .string(try workspaceChangeRequiredText(change, "heading", kind: kind))
        }
        if workspaceChangeHas(change, "paragraph_id") {
            args["paragraphId"] = .string(try workspaceChangeRequiredText(change, "paragraph_id", kind: kind))
        }
        if workspaceChangeHas(change, "position") {
            let position = try workspaceChangeRequiredText(change, "position", kind: kind)
            guard ["end", "below_title"].contains(position) else {
                throw workspaceMutateInvalid("change.position must be end or below_title")
            }
            args["position"] = .string(position)
        }
        if try workspaceChangeFlag(change, "clear_existing_section_links", kind: kind) == true {
            args["clearExistingSectionLinks"] = .bool(true)
        }
        let hasTarget = workspaceChangeHas(change, "target_note_uuid")
        let hasTargetFolder = workspaceChangeHas(change, "target_folder_identifier")
        if hasTargetFolder, !hasTarget {
            throw workspaceMutateInvalid(
                "change.target_folder_identifier goes with another note's target_note_uuid"
            )
        }
        if hasTarget {
            let target = try workspaceChangeRequiredText(change, "target_note_uuid", kind: kind)
            args["target"] = .string(target)
            if hasTargetFolder {
                let targetFolder = try workspaceChangeRequiredText(
                    change,
                    "target_folder_identifier",
                    kind: kind
                )
                // A folder guard for the note itself is the engine's
                // refusal too; a guard for another note rides along.
                guard
                    UUID(uuidString: target) == nil || UUID(uuidString: id) == nil
                        || target.caseInsensitiveCompare(id) != .orderedSame
                else {
                    throw workspaceMutateInvalid(
                        "change.target_folder_identifier goes with another note's target_note_uuid"
                    )
                }
                args["targetFolderIdentifier"] = .string(targetFolder)
            } else if UUID(uuidString: target) != nil, UUID(uuidString: id) != nil,
                target.caseInsensitiveCompare(id) != .orderedSame
            {
                throw workspaceMutateInvalid(
                    "A link into another note needs change.target_folder_identifier"
                )
            }
        }
        return planned("notes_link", args)
    case "checklist_add":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["items", "checked", "replace"], kind: kind)
        let items = try workspaceRequiredArray(
            change,
            "items",
            "change.items is required for a checklist_add change"
        )
        var args: [String: Value] = ["action": .string("add"), "items": .array(items)]
        if let checked = try workspaceChangeFlag(change, "checked", kind: kind) {
            args["done"] = .bool(checked)
        }
        if try workspaceChangeFlag(change, "replace", kind: kind) == true {
            args["replace"] = .bool(true)
        }
        return planned("notes_checklist", args)
    case "check", "uncheck":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["index", "match"], kind: kind)
        let hasIndex = workspaceChangeHas(change, "index")
        let hasMatch = workspaceChangeHas(change, "match")
        guard hasIndex != hasMatch else {
            throw workspaceMutateInvalid("check and uncheck take exactly one of change.index and change.match")
        }
        var args: [String: Value] = [
            "action": .string("set"),
            "done": .bool(kind == "check"),
        ]
        if hasIndex {
            guard case .int(let index)? = change["index"], index >= 0 else {
                throw workspaceMutateInvalid("change.index must be a non-negative integer")
            }
            args["index"] = .int(index)
            return planned("notes_checklist", args, checklistIndex: index)
        }
        let match = try workspaceChangeRequiredText(change, "match", kind: kind)
        args["text"] = .string(match)
        return planned("notes_checklist", args, checklistMatch: match)
    case "add_tags", "remove_tags":
        try workspaceRefuseUnknownChangeKeys(change, allowed: ["tags"], kind: kind)
        let tags = try workspaceRequiredArray(
            change,
            "tags",
            "change.tags is required for a \(kind) change"
        )
        return planned(
            "notes_native_tags",
            ["action": .string(kind == "add_tags" ? "add" : "remove"), "tags": .array(tags)]
        )
    case "pin", "unpin":
        try workspaceRefuseUnknownChangeKeys(change, allowed: [], kind: kind)
        return planned("notes_pin", ["pinned": .bool(kind == "pin")])
    default:
        throw workspaceMutateInvalid(
            "kind must be one of: \(workspaceChangeKinds.joined(separator: ", "))"
        )
    }
}

// MARK: - Checklist match resolution

/// How an engine check-by-match resolves against a note's checklist items,
/// or the engine-shaped refusal it produces.
enum WorkspaceChecklistMatchResolution: Equatable, Sendable {
    case found(Int)
    case failure(code: String, message: String)
}

/// Resolves an engine `match` against checklist item texts as the engine's
/// helper does: the needle and each item are trimmed (attachment glyphs
/// dropped from the item), an exact case-insensitive equality wins, and
/// failing that exactly one item containing the needle wins. Several exact
/// or several containing items are ambiguous, and none is not found.
func workspaceResolveChecklistMatch(
    _ match: String,
    itemTexts: [String]
) -> WorkspaceChecklistMatchResolution {
    let needle = match.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else {
        return .failure(code: "invalid_request", message: "Checklist item not found")
    }
    let loweredNeedle = needle.lowercased()
    var exact: [Int] = []
    var containing: [Int] = []
    for (index, raw) in itemTexts.enumerated() {
        let item = raw.replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if item.range(of: loweredNeedle) == nil { continue }
        if item == loweredNeedle {
            exact.append(index)
        } else {
            containing.append(index)
        }
    }
    let matches = exact.isEmpty ? containing : exact
    if matches.count > 1 {
        return .failure(
            code: "ambiguous_paragraph",
            message: "match fits \(matches.count) checklist items; use a longer match or the item index"
        )
    }
    guard let found = matches.first else {
        return .failure(code: "invalid_request", message: "Checklist item not found")
    }
    return .found(found)
}

// MARK: - Batch preview folder validation

/// Whether two folder identifiers are in comparable forms and provably
/// name different folders: both UUIDs, or a scripting id against the
/// stamped scripting id. Mixed forms with no stamp of the supplied form
/// cannot be told apart without the id mapper, so they pass here and the
/// apply's own folder guard (each reviewed item carries the stamped
/// folder) is what holds.
private func workspaceFolderStampProvesMismatch(
    supplied: String,
    item: [String: Value]
) -> Bool {
    let suppliedLower = supplied.lowercased()
    let stamps = ["ifFolderIdentifier", "folderIdentifier", "folderScriptIdentifier"]
        .compactMap { item[$0]?.stringValue }
    if stamps.contains(where: { $0.lowercased() == suppliedLower }) { return false }
    let isUUID = UUID(uuidString: supplied) != nil
    let isCoreData = suppliedLower.hasPrefix("x-coredata://")
    if isUUID,
        let stamped = item["folderIdentifier"]?.stringValue,
        UUID(uuidString: stamped) != nil
    {
        return true
    }
    if isCoreData, item["folderScriptIdentifier"]?.stringValue != nil {
        return true
    }
    if !isUUID, !isCoreData, !stamps.isEmpty {
        return true
    }
    return false
}

/// Validates a native batch preview result against the folders the caller
/// supplied, per item: an item whose note is provably in another folder
/// becomes the native dry run's own per-item error shape, so it carries no
/// reviewed token to apply. Items the dry run already failed, and items
/// whose folder cannot be compared in the supplied form, pass unchanged.
func workspaceValidatedBatchPreview(
    _ value: Value,
    guards: [WorkspaceBatchFolderGuard]
) -> Value {
    guard var result = value.objectValue, let items = result["items"]?.arrayValue else {
        return value
    }
    var validated = items
    for guardItem in guards {
        guard
            let position = validated.firstIndex(where: { item in
                guard let object = item.objectValue else { return false }
                if object["error"]?.stringValue != nil { return false }
                let identifiers = [
                    object["identifier"]?.stringValue, object["id"]?.stringValue,
                    object["scriptIdentifier"]?.stringValue,
                ]
                .compactMap { $0 }
                return identifiers.contains {
                    $0.caseInsensitiveCompare(guardItem.identifier) == .orderedSame
                }
            }),
            let object = validated[position].objectValue,
            workspaceFolderStampProvesMismatch(supplied: guardItem.folderIdentifier, item: object)
        else { continue }
        validated[position] = .object([
            "id": .string(guardItem.identifier),
            "error": .string("the note is not in folder \(guardItem.folderIdentifier) anymore"),
        ])
    }
    result["items"] = .array(validated)
    return .object(result)
}

// MARK: - The dispatcher

/// Runs one workspace change at most once per operation ID, as the plugin
/// dispatcher does. Errors before execution (a bad ID, an unlisted tool, a
/// refused plan) come back as engine-shaped error values and are not
/// journaled; errors from the change itself, including a refusal because this client is not
/// offered the change's native tool, are journaled as the recorded result, so a retry returns
/// the same answer without running again.
struct NotesWorkspaceMutateDispatcher {
    /// The native tools a change may dispatch to, by name.
    var toolsProvider: @Sendable () -> [Tool]
    var journal: NotesWorkspaceJournalStore

    func run(operationID: String, tool: String, arguments: [String: Value]) async throws -> (
        value: Value, isError: Bool
    ) {
        guard workspaceOperationIDIsValid(operationID) else {
            return (
                workspaceMutateErrorValue(
                    code: "invalid_operation_id",
                    message: "operationId must be 12 to 128 letters, digits, - or _"
                ),
                true
            )
        }
        guard let canonical = workspaceMutateToolNames[tool] else {
            return (
                workspaceMutateErrorValue(code: "tool_not_allowed", message: "\(tool) is not a workspace change"),
                true
            )
        }
        let plan: WorkspaceMutatePlan
        do {
            plan = try workspaceMutatePlan(tool: canonical, arguments: arguments)
        } catch let error as WorkspaceMutateError {
            return (workspaceMutateErrorValue(code: error.code, message: error.message), true)
        }
        let digest = workspaceOperationDigest(tool: canonical, arguments: arguments)
        let begin: NotesWorkspaceJournalBegin
        do {
            begin = try journal.begin(
                operationID: operationID,
                digest: digest,
                tool: canonical,
                started: Date().timeIntervalSince1970
            )
        } catch {
            return (
                workspaceMutateErrorValue(code: "os_error", message: ToolErrorText.message(for: error)),
                true
            )
        }
        switch begin {
        case .conflict:
            return (
                workspaceMutateErrorValue(
                    code: "operation_conflict",
                    message: "This operation ID was already used for a different change"
                ),
                true
            )
        case .inProgress:
            return (
                workspaceMutateErrorValue(
                    code: "operation_in_progress",
                    message: "This change was already started. Refresh and check the note before trying again."
                ),
                true
            )
        case .replay(let result, let isError):
            return (result, isError)
        case .started:
            break
        }
        // The change runs the native tool directly, so it is gated like an engine relay: the
        // client must be offered the inner tool (see `ToolCallContext.offeredToolNames`), which
        // also covers a tool switched off in Settings, since switched-off tools are not offered.
        // The refusal is journaled as the change's recorded result, so a retry with this ID
        // replays it instead of running the change.
        if let offered = ToolCallContext.offeredToolNames, !offered.contains(plan.tool) {
            let result = workspaceMutateErrorValue(
                code: "tool_not_available",
                message:
                    "This change needs \(plan.tool), which this client can't use now. "
                    + "Check the service, its changes switch, the tool's switch, and the access token. Nothing was changed."
            )
            try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
            return (result, true)
        }
        guard let nativeTool = toolsProvider().first(where: { $0.name == plan.tool }) else {
            let result = workspaceMutateErrorValue(
                code: "tool_not_available",
                message: "The native tool \(plan.tool) is not available, so the change was not made."
            )
            try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
            return (result, true)
        }
        do {
            var plannedArguments = plan.arguments
            if let match = plan.checklistMatch {
                // Resolve the engine's check-by-match to an item index
                // through the checklist read, inside the journaled
                // execution: a replay returns the recorded result without
                // reading again, and a cancellation here abandons the ID
                // like any other queued change. The resolution is also
                // the preview's note-dependent check the native set dry
                // run does not make (the item exists, and is not
                // ambiguous), for previews and applies alike.
                guard let idValue = plannedArguments["id"] else {
                    throw WorkspaceMutateError(
                        code: "bridge_failed",
                        message: "The checklist change lost the note's id."
                    )
                }
                let listing = try await nativeTool.callAsFunction([
                    "action": .string("get"), "id": idValue,
                ])
                guard let items = listing.objectValue?["items"]?.arrayValue else {
                    let result = workspaceMutateErrorValue(
                        code: "bridge_failed",
                        message: "The checklist could not be read, so the change was not made."
                    )
                    try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
                    return (result, true)
                }
                let texts = items.map { $0.objectValue?["text"]?.stringValue ?? "" }
                switch workspaceResolveChecklistMatch(match, itemTexts: texts) {
                case .found(let index):
                    plannedArguments.removeValue(forKey: "text")
                    plannedArguments["index"] = .int(index)
                case .failure(let code, let message):
                    let result = workspaceMutateErrorValue(code: code, message: message)
                    try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
                    return (result, true)
                }
            }
            if let index = plan.checklistIndex {
                // Bounds-check a check by index through the same checklist
                // read, inside the journaled execution, for previews and
                // applies alike: an out-of-range index refuses here with the
                // engine's shape instead of reaching the writing call.
                guard let idValue = plannedArguments["id"] else {
                    throw WorkspaceMutateError(
                        code: "bridge_failed",
                        message: "The checklist change lost the note's id."
                    )
                }
                let listing = try await nativeTool.callAsFunction([
                    "action": .string("get"), "id": idValue,
                ])
                guard let items = listing.objectValue?["items"]?.arrayValue else {
                    let result = workspaceMutateErrorValue(
                        code: "bridge_failed",
                        message: "The checklist could not be read, so the change was not made."
                    )
                    try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
                    return (result, true)
                }
                guard index < items.count else {
                    let result = workspaceMutateErrorValue(
                        code: "invalid_index",
                        message: "The note has \(items.count) checklist items; index is zero based."
                    )
                    try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
                    return (result, true)
                }
            }
            if Task.isCancelled {
                try? journal.abandon(operationID: operationID, digest: digest)
                throw CancellationError()
            }
            let rawValue = try await nativeTool.callAsFunction(plannedArguments)
            // A batch preview validates the supplied folders against the
            // folders the dry run stamped, per item, before the result is
            // recorded, so a replay returns the same validated items.
            let value =
                plan.batchFolderGuards.isEmpty
                ? rawValue
                : workspaceValidatedBatchPreview(rawValue, guards: plan.batchFolderGuards)
            try? journal.finish(operationID: operationID, digest: digest, result: value, isError: false)
            return (value, false)
        } catch is CancellationError {
            // Do not abandon the journal entry on cancellation: once nativeTool may have
            // started or committed, keeping the in-progress record preserves at-most-once
            // semantics so a retry cannot double-mutate.
            throw CancellationError()
        } catch {
            let result = workspaceMutateErrorValue(
                code: workspaceMutateNativeErrorCode(error),
                message: ToolErrorText.message(for: error)
            )
            try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
            return (result, true)
        }
    }
}

/// The engine-shaped code for an error a native tool threw: a bridge
/// failure's own code, an invalid-argument refusal, or the engine's
/// catch-all.
func workspaceMutateNativeErrorCode(_ error: Error) -> String {
    if let refusal = error as? WorkspaceMutateError { return refusal.code }
    if let failure = error as? NotesPrivate.Failure { return failure.code }
    if let writeError = error as? NotesWriteError, case .invalid = writeError { return "invalid_argument" }
    if ToolErrorText.message(for: error).hasPrefix("Invalid argument:") { return "invalid_argument" }
    return "notesctl_error"
}

// MARK: - Argument-aware write classification

/// Whether a workspace change only previews: every `notes_preview_*` change plans its native
/// tool with `dryRun`, and a reviewed move previews when its own arguments carry `dryRun`.
func workspaceMutateIsPreviewChange(_ tool: String, arguments: [String: Value]) -> Bool {
    let canonical = workspaceMutateToolNames[tool] ?? tool
    switch canonical {
    case "notes_preview_add_content", "notes_preview_attach_file", "notes_preview_batch",
        "notes_preview_change", "notes_preview_delete_table_row", "notes_preview_drawing",
        "notes_preview_edit", "notes_preview_prune_table", "notes_preview_trash":
        return true
    case "notes_move_reviewed":
        // The two spellings must agree to count as a preview (the plan refuses
        // a disagreement or a wrong type outright, so this only decides which
        // refusal the caller meets first).
        if let snake = arguments["dry_run"]?.boolValue,
            let camel = arguments["dryRun"]?.boolValue,
            snake != camel
        {
            return false
        }
        return workspaceArgBoolLenient(arguments, ["dry_run", "dryRun"]) == true
    default:
        return false
    }
}

/// Whether one call of `tool` changes something, by its arguments: a call a tool's own
/// classification counts as a read (a `NotesPrivate.isWrite` dry run or read action, a preview
/// workspace change) is a read even though the tool's annotation says it can change things.
/// Anything else keeps the annotation's answer, so an unknown tool counts as a change.
func workspaceCallIsWrite(_ tool: Tool, arguments: [String: Value]) -> Bool {
    guard tool.isWrite else { return false }
    if tool.name == NotesWorkspaceMutateTools.toolName {
        guard let change = arguments["tool"]?.stringValue else { return true }
        return !workspaceMutateIsPreviewChange(
            change,
            arguments: arguments["arguments"]?.objectValue ?? [:]
        )
    }
    let plain = (try? NotesPrivateArguments.plain(arguments)) ?? [:]
    return NotesPrivate.isWrite(tool: tool.name, arguments: plain)
}

// MARK: - The tool

/// `notes_mutate_workspace`, iMCP+'s native answer to the engine plugin's
/// `notes_workspace_mutate`, which it replaces.
enum NotesWorkspaceMutateTools {
    static let toolName = "notes_mutate_workspace"

    static func tool(
        toolsProvider: @escaping @Sendable () -> [Tool],
        journal: NotesWorkspaceJournalStore = .shared
    ) -> Tool {
        let dispatcher = NotesWorkspaceMutateDispatcher(toolsProvider: toolsProvider, journal: journal)
        return Tool(
            name: toolName,
            description:
                "Make one note change at most once. operationId is a new identifier of 12 to 128 letters, digits, - or _ for each change. Repeating a call with the same identifier and the same change returns the first result instead of changing anything again; the same identifier with a different change is refused, and a change that started without a recorded result is reported as in progress. tool names the change \(workspaceMutateCanonicalTools.joined(separator: ", ")), in the engine's notes_* names or its notesctl_* spellings; arguments are that change's arguments in the engine's shapes (note_uuid, folder_identifier, revision_before, data_base64 with filename; mac_path is refused, because the workspace attaches uploaded bytes only). Preview changes plan without writing; apply changes need the preview's revisionBefore, and are refused when the note changed since. The drawing pair runs through notes_edit's insert_drawing edit and the prune pair through its prune_table edit, so their tokens bind the drawing and both tables as the engine's do. A reviewed change (notes_preview_change / notes_apply_change) supports every kind: edit and highlight through notes_edit (highlight needs match), add_table through notes_table (rows required), link, link_card and section_link through notes_link, checklist_add, check and uncheck through notes_checklist (a check match prefers an exact item, else the one item containing it), add_tags and remove_tags through notes_native_tags, and pin and unpin through notes_pin. A batch preview validates each supplied folderIdentifier against the folder its dry run stamps, per item, so a note that is provably elsewhere comes back as that item's error instead of a reviewed item. Previews refuse note-dependent targets up front, as the engine's do: a missing or ambiguous after-match paragraph, heading, or checklist item (by match or by an out-of-range index), a missing section-link target note, paragraph, or target folder, and a ragged or oversized add_table. A native revisionBefore binds the note, its folder, its text, and a digest of the change's own arguments for the tags, checklist, link, and table-create kinds, so an apply under different arguments is refused as stale (pin binds the pinned state instead, and a drawing token binds the drawing, a prune token both tables, and a table-row token the table, as the engine's do); a cross-note section-link token also binds the target note's folder and text. Each change needs the same permissions as the native tool that makes it (notes_create_markdown, notes_edit, notes_append_rich, notes_add_attachment, notes_move, notes_delete, notes_batch_move, notes_batch_delete, notes_native_tags, notes_checklist, notes_pin, notes_table, notes_link, notes_create_folder). This is iMCP+'s own answer to the Notes engine's notes_workspace_mutate tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "operationId": .string(
                        description: "A new identifier for this change, 12 to 128 letters, digits, - or _",
                        minLength: 12,
                        maxLength: 128
                    ),
                    "tool": .string(
                        description: "The change to make, by its engine name",
                        enum: workspaceMutateCanonicalTools.map { .string($0) }
                    ),
                    "arguments": .object(
                        description: "The change's own arguments, in the engine tool's shapes",
                        properties: [:],
                        additionalProperties: true
                    ),
                ],
                required: ["operationId", "tool", "arguments"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Apply a Notes Change (Workspace)",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let operationID = arguments["operationId"]?.stringValue else {
                throw NotesWriteError.invalid("operationId is required")
            }
            guard let tool = arguments["tool"]?.stringValue else {
                throw NotesWriteError.invalid("tool is required")
            }
            guard let changeArguments = arguments["arguments"]?.objectValue else {
                throw NotesWriteError.invalid("arguments must be an object")
            }
            let (value, isError) = try await dispatcher.run(
                operationID: operationID,
                tool: tool,
                arguments: changeArguments
            )
            if isError {
                let text = value.objectValue?["message"]?.stringValue ?? "The workspace change failed."
                ToolCallContext.reply?.set(
                    ToolReply(
                        content: [.object(["type": .string("text"), "text": .string(text)])],
                        structuredContent: value,
                        meta: nil,
                        isError: true
                    )
                )
            }
            return value
        }
    }
}
