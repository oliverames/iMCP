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
// A change with no native two-step equivalent is refused before anything
// is journaled, with the engine's error shape and a message naming the
// native tool to call directly instead.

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
        guard let data = try? Data(contentsOf: file),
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
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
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
        try data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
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
    "notes_preview_attach_file": "notes_preview_attach_file",
    "notes_preview_change": "notes_preview_change",
    "notes_apply_change": "notes_apply_change",
    "notes_preview_drawing": "notes_preview_drawing",
    "notes_apply_drawing": "notes_apply_drawing",
    "notes_preview_delete_table_row": "notes_preview_delete_table_row",
    "notes_apply_delete_table_row": "notes_apply_delete_table_row",
    "notes_preview_prune_table": "notes_preview_prune_table",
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
}

private func workspaceMutateInvalid(_ message: String) -> WorkspaceMutateError {
    WorkspaceMutateError(code: "invalid_argument", message: message)
}

private func workspaceMutateUnsupported(_ message: String) -> WorkspaceMutateError {
    WorkspaceMutateError(code: "unsupported_change", message: message)
}

private func workspaceArgString(_ arguments: [String: Value], _ keys: [String]) -> String? {
    for key in keys {
        if let value = arguments[key]?.stringValue { return value }
    }
    return nil
}

private func workspaceArgBool(_ arguments: [String: Value], _ keys: [String]) -> Bool? {
    for key in keys {
        if let value = arguments[key]?.boolValue { return value }
    }
    return nil
}

/// The note a guarded change names (`note_uuid` in the engine's spellings).
private func workspaceGuardedNote(_ arguments: [String: Value]) throws -> (id: String, folder: String) {
    guard let id = workspaceArgString(arguments, ["note_uuid", "note_id", "id"]), !id.isEmpty else {
        throw workspaceMutateInvalid("note_uuid is required")
    }
    guard let folder = workspaceArgString(arguments, ["folder_identifier", "folderIdentifier"]), !folder.isEmpty else {
        throw workspaceMutateInvalid("folder_identifier is required")
    }
    return (id, folder)
}

private func workspaceRequiredString(
    _ arguments: [String: Value],
    _ keys: [String],
    _ message: String
) throws -> String {
    guard let value = workspaceArgString(arguments, keys), !value.isEmpty else {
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

/// Plans one canonical change onto its native tool and arguments. Throws
/// the engine-shaped refusal (before anything is journaled) when the
/// change names no native two-step: a drawing, a prune, a `change` kind
/// other than edit or highlight, an attach carrying a revision token, or
/// arguments the engine's own checks refuse (a staged `mac_path`, an
/// attach without uploaded bytes).
func workspaceMutatePlan(tool: String, arguments: [String: Value]) throws -> WorkspaceMutatePlan {
    switch tool {
    case "notes_create_from_blocks":
        let title = try workspaceRequiredString(arguments, ["title"], "title is required")
        let blocks = try workspaceRequiredArray(arguments, "blocks", "blocks is required")
        var native: [String: Value] = ["title": .string(title), "blocks": .array(blocks)]
        if let folder = workspaceArgString(arguments, ["folder"]) { native["folder"] = .string(folder) }
        if let account = workspaceArgString(arguments, ["account"]) { native["account"] = .string(account) }
        return WorkspaceMutatePlan(tool: "notes_create_markdown", arguments: native)

    case "notes_import_markdown":
        let markdown = try workspaceRequiredString(arguments, ["markdown"], "markdown is required")
        let title = try workspaceRequiredString(arguments, ["title"], "title is required")
        var native: [String: Value] = ["markdown": .string(markdown), "title": .string(title)]
        if let folder = workspaceArgString(arguments, ["folder"]) { native["folder"] = .string(folder) }
        return WorkspaceMutatePlan(tool: "notes_create_markdown", arguments: native)

    case "notes_move_reviewed":
        guard let id = workspaceArgString(arguments, ["note_id", "note_uuid", "id"]), !id.isEmpty else {
            throw workspaceMutateInvalid("note_id is required")
        }
        let folder = try workspaceRequiredString(arguments, ["folder"], "folder is required")
        var native: [String: Value] = ["id": .string(id), "folder": .string(folder)]
        if let guardFolder = workspaceArgString(arguments, ["folder_identifier", "folderIdentifier"]) {
            native["folderIdentifier"] = .string(guardFolder)
        }
        if let dryRun = workspaceArgBool(arguments, ["dry_run", "dryRun"]) { native["dryRun"] = .bool(dryRun) }
        if let revision = workspaceArgString(arguments, ["revision_before", "revisionBefore"]) {
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_move", arguments: native)

    case "notes_mkfolder":
        let name = try workspaceRequiredString(arguments, ["name"], "name is required")
        var native: [String: Value] = ["name": .string(name)]
        if let parent = workspaceArgString(arguments, ["parent"]) { native["parent"] = .string(parent) }
        if let account = workspaceArgString(arguments, ["account"]) { native["account"] = .string(account) }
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
        if let checked = workspaceArgBool(arguments, ["checked"]) { native["done"] = .bool(checked) }
        return WorkspaceMutatePlan(tool: "notes_checklist", arguments: native)

    case "notes_check", "notes_uncheck":
        let (id, folder) = try workspaceGuardedNote(arguments)
        var native: [String: Value] = [
            "action": .string("set"), "id": .string(id),
            "done": .bool(tool == "notes_check"),
            "folderIdentifier": .string(folder),
        ]
        if let index = arguments["index"]?.intValue {
            native["index"] = .int(index)
        } else if let match = arguments["match"]?.stringValue {
            // The engine's match finds by containing text; the native set
            // takes exact item text, so a containing-only match is refused
            // by the native tool rather than widened here.
            native["text"] = .string(match)
        } else {
            throw workspaceMutateInvalid("index or match is required")
        }
        return WorkspaceMutatePlan(tool: "notes_checklist", arguments: native)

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
        if let preserve = workspaceArgBool(arguments, ["preserve_attachments", "preserveAttachments"]) {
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
        guard let data = workspaceArgString(arguments, ["data_base64", "dataBase64"]),
            let filename = workspaceArgString(arguments, ["filename"]), !filename.isEmpty
        else {
            throw workspaceMutateInvalid("Attach a file with data_base64 and filename")
        }
        if tool == "notes_attach_file",
            workspaceArgString(arguments, ["revision_before", "revisionBefore"]) != nil
        {
            throw workspaceMutateUnsupported(
                "notes_attach_file with revision_before is not supported through the workspace dispatcher: "
                    + "the native attach (notes_add_attachment) takes a folder guard, not a revision token. "
                    + "Preview with notes_preview_attach_file, then attach with its dryRun result as the check."
            )
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "dataBase64": .string(data), "filename": .string(filename),
        ]
        if let uti = workspaceArgString(arguments, ["uti"]) { native["uti"] = .string(uti) }
        if tool == "notes_preview_attach_file" { native["dryRun"] = .bool(true) }
        return WorkspaceMutatePlan(tool: "notes_add_attachment", arguments: native)

    case "notes_preview_batch":
        let operation = try workspaceRequiredString(arguments, ["operation"], "operation is required")
        let notes = try workspaceRequiredArray(arguments, "notes", "notes is required")
        var ids: [Value] = []
        for note in notes {
            guard let object = note.objectValue,
                let identifier = object["identifier"]?.stringValue, !identifier.isEmpty,
                object["folderIdentifier"]?.stringValue != nil
            else {
                throw workspaceMutateInvalid("each note needs identifier and folderIdentifier")
            }
            ids.append(.string(identifier))
        }
        // The per-note folderIdentifier guards are validated here, as the
        // engine validates them, but the native batch preview reads the
        // folders itself on its dry run; the guards are not carried over.
        switch operation {
        case "trash":
            return WorkspaceMutatePlan(
                tool: "notes_batch_delete",
                arguments: ["ids": .array(ids), "dryRun": .bool(true)]
            )
        case "move":
            let folder = try workspaceRequiredString(arguments, ["folder"], "folder is required for a move")
            return WorkspaceMutatePlan(
                tool: "notes_batch_move",
                arguments: ["ids": .array(ids), "folder": .string(folder), "dryRun": .bool(true)]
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
        throw workspaceMutateUnsupported(
            "\(tool) is not supported through the workspace dispatcher: iMCP+ has no native drawing-create "
                + "tool (a drawing from SVG or a drawing object needs the engine's PencilKit helper)."
        )

    case "notes_preview_prune_table", "notes_apply_prune_table":
        throw workspaceMutateUnsupported(
            "\(tool) is not supported through the workspace dispatcher: iMCP+ has no native prune for a "
                + "hidden table, and its token would not bind both tables as the engine's does."
        )

    default:
        throw WorkspaceMutateError(code: "tool_not_allowed", message: "\(tool) is not a workspace change")
    }
}

/// Plans a reviewed `change`: only the kinds with a native dry-run and
/// revision-token two-step (edit operations and highlight, both through
/// `notes_edit`) are supported; the rest name the direct native tool.
private func workspaceChangePlan(tool: String, arguments: [String: Value]) throws -> WorkspaceMutatePlan {
    let (id, folder) = try workspaceGuardedNote(arguments)
    guard let kind = workspaceArgString(arguments, ["kind"]), !kind.isEmpty else {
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
    func planned(operations: [Value]) -> WorkspaceMutatePlan {
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder), "operations": .array(operations),
        ]
        if isPreview {
            native["dryRun"] = .bool(true)
        } else if let revision {
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_edit", arguments: native)
    }
    switch kind {
    case "edit":
        guard let operations = change["operations"]?.arrayValue else {
            throw workspaceMutateInvalid("change.operations is required for an edit change")
        }
        return planned(operations: operations)
    case "highlight":
        guard let color = change["color"]?.stringValue else {
            throw workspaceMutateInvalid("change.color is required for a highlight change")
        }
        guard ["Purple", "Pink", "Orange", "Mint", "Blue"].contains(color) else {
            throw workspaceMutateInvalid(
                "change.color must be one of: Purple, Pink, Orange, Mint, Blue"
            )
        }
        guard let match = change["match"]?.stringValue, !match.isEmpty else {
            throw workspaceMutateUnsupported(
                "a highlight change without match is not supported through the workspace dispatcher: "
                    + "notes_edit highlights one named stretch of text. Pass match, or use notes_edit directly."
            )
        }
        var native: [String: Value] = [
            "id": .string(id), "folderIdentifier": .string(folder),
            "edits": .array([
                .object([
                    "op": .string("format_text"),
                    "paragraph": .object(["containing": .string(match)]),
                    "find": .string(match),
                    "highlight": .string(color),
                ])
            ]),
        ]
        if isPreview {
            native["dryRun"] = .bool(true)
        } else if let revision {
            native["revisionBefore"] = .string(revision)
        }
        return WorkspaceMutatePlan(tool: "notes_edit", arguments: native)
    default:
        let direct: [String: String] = [
            "add_table": "notes_table",
            "link": "notes_link",
            "link_card": "notes_link",
            "section_link": "notes_link",
            "checklist_add": "notes_checklist",
            "check": "notes_checklist",
            "uncheck": "notes_checklist",
            "add_tags": "notes_native_tags",
            "remove_tags": "notes_native_tags",
            "pin": "notes_pin",
            "unpin": "notes_pin",
        ]
        let directTool = direct[kind] ?? "the dedicated native tool"
        throw workspaceMutateUnsupported(
            "\(tool) kind \"\(kind)\" is not supported through the workspace dispatcher: it has no native "
                + "dry-run and revision-token pair. Call \(directTool) directly instead."
        )
    }
}

// MARK: - The dispatcher

/// Runs one workspace change at most once per operation ID, as the plugin
/// dispatcher does. Errors before execution (a bad ID, an unlisted tool, a
/// refused plan) come back as engine-shaped error values and are not
/// journaled; errors from the change itself are journaled as the recorded
/// result, so a retry returns the same answer without running again.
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
        guard let nativeTool = toolsProvider().first(where: { $0.name == plan.tool }) else {
            let result = workspaceMutateErrorValue(
                code: "tool_not_available",
                message: "The native tool \(plan.tool) is not available, so the change was not made."
            )
            try? journal.finish(operationID: operationID, digest: digest, result: result, isError: true)
            return (result, true)
        }
        do {
            let value = try await nativeTool.callAsFunction(plan.arguments)
            try? journal.finish(operationID: operationID, digest: digest, result: value, isError: false)
            return (value, false)
        } catch is CancellationError {
            // Cancelled while queued: the change never ran, so the ID is
            // free again, as in the plugin.
            try? journal.abandon(operationID: operationID, digest: digest)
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
    if let failure = error as? NotesPrivate.Failure { return failure.code }
    if let writeError = error as? NotesWriteError, case .invalid = writeError { return "invalid_argument" }
    if ToolErrorText.message(for: error).hasPrefix("Invalid argument:") { return "invalid_argument" }
    return "notesctl_error"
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
                "Make one note change at most once. operationId is a new identifier of 12 to 128 letters, digits, - or _ for each change. Repeating a call with the same identifier and the same change returns the first result instead of changing anything again; the same identifier with a different change is refused, and a change that started without a recorded result is reported as in progress. tool names the change \(workspaceMutateCanonicalTools.joined(separator: ", ")), in the engine's notes_* names or its notesctl_* spellings; arguments are that change's arguments in the engine's shapes (note_uuid, folder_identifier, revision_before, data_base64 with filename; mac_path is refused, because the workspace attaches uploaded bytes only). Preview changes plan without writing; apply changes need the preview's revisionBefore, and are refused when the note changed since. A reviewed change (notes_preview_change / notes_apply_change) is supported only for its edit and highlight kinds, through notes_edit; its drawing and prune tools are not supported here. Each change needs the same permissions as the native tool that makes it (notes_create_markdown, notes_edit, notes_append_rich, notes_add_attachment, notes_move, notes_delete, notes_batch_move, notes_batch_delete, notes_native_tags, notes_checklist, notes_pin, notes_create_folder). This is iMCP+'s own answer to the Notes engine's notes_workspace_mutate tool, which it replaces.",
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
