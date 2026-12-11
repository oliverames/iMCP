import Foundation
import MCP

/// Answers the Notes engine's trash and move calls for notes that have attachments.
///
/// The engine's own trash goes through a private route that makes Notes mark every attachment of the note for
/// deletion about 9 to 25 seconds later, and Notes removes the marked rows when it quits. A note moved out of
/// Recently Deleted by Notes' scripting `move` has its attachments marked the same way. So when a trash or move
/// call (`notes_preview_trash`, `notes_trash`, `notes_move_reviewed`, `notes_preview_batch`,
/// `notes_apply_batch`) names a note that has attachments, iMCP answers it here: a trash with the same code as
/// `notes_delete`, a move with the same code as `notes_move` (which takes a note in Recently Deleted out through
/// `notes_recover`'s code). The answer has the engine's shape: the same envelope (`tool`, `exitCode`, `succeeded`,
/// `result`, ...), `revisionBefore` and `items` in a preview, and a status per note.
///
/// Notes' own delete has marked a trashed note's attachments too, about 45 seconds after the delete (seen live on
/// 2026-12-02). So the check right after a trash covers only its first seconds; a background watch then clears any
/// mark for about 90 seconds (`NotesAttachmentGuard.startTrashWatch`), and `notes_recover` clears marks again when
/// the note is restored.
///
/// The same changes made through `notes_workspace_mutate` and a `move` through `notes_run` are refused with
/// the tool to use instead, since they would bypass this.
///
/// The app does this, not the engine, because the engine runs in the helper and can't send Apple events in the
/// app's name. Every other call goes to the engine unchanged.
///
/// A preview that reaches here gives each note a `revisionBefore` of `imcp-notes-delete-v1:` (or
/// `imcp-notes-move-v1:`) and the hash of the note's text, so the apply step is refused if the note changed in
/// between, as the engine's is. A batch is handled whole when any note in it has attachments, so that its
/// previewed `items` all belong to one route.
struct NotesAttachmentTrash: Sendable {
    static let tokenPrefix = "imcp-notes-delete-v1:"
    static let lockedToken = tokenPrefix + "locked"
    static let moveTokenPrefix = "imcp-notes-move-v1:"
    static let moveLockedToken = moveTokenPrefix + "locked"
    static let tools: Set<String> = [
        "notes_preview_trash", "notes_trash", "notes_preview_batch", "notes_apply_batch",
        "notes_move_reviewed", "notes_workspace_mutate", "notes_run",
    ]

    let mapper: any NotesIDMapping
    let runner: any NotesScriptRunning
    let attachmentGuard: NotesAttachmentGuard
    let recovery: any NotesRecovering
    /// The Notes engine's widget meta key, from its description. Injected in tests;
    /// nil asks the catalog. Without either, results carry no widget hints.
    let widgetMetaKey: String?

    init(
        mapper: any NotesIDMapping,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard,
        recovery: any NotesRecovering = NotesRecoveryUnavailable(),
        widgetMetaKey: String? = nil
    ) {
        self.mapper = mapper
        self.runner = runner
        self.attachmentGuard = attachmentGuard
        self.recovery = recovery
        self.widgetMetaKey = widgetMetaKey
    }

    private enum Operation {
        case trash
        case move(folder: String)
    }

    /// The result of the call, or nil when the engine should run it.
    func intercept(tool: String, arguments: [String: Value]) async throws -> EngineResult? {
        switch tool {
        case "notes_preview_trash":
            guard let uuid = arguments["note_uuid"]?.stringValue, await attachmentCount(ofNote: uuid) != 0 else {
                return nil
            }
            return await single(tool, uuid, .trash, folder: arguments["folder_identifier"]?.stringValue, apply: nil)
        case "notes_trash":
            guard let uuid = arguments["note_uuid"]?.stringValue else { return nil }
            let revision = arguments["revision_before"]?.stringValue ?? ""
            if revision.hasPrefix(Self.tokenPrefix) {
                return await single(
                    tool,
                    uuid,
                    .trash,
                    folder: arguments["folder_identifier"]?.stringValue,
                    apply: revision
                )
            }
            // A preview that the engine made, for a note that has attachments by now.
            guard await attachmentCount(ofNote: uuid) != 0 else { return nil }
            return failure(tool, code: "revision_conflict", message: Self.previewAgain)
        case "notes_move_reviewed":
            guard let note = arguments["note_id"]?.stringValue, let folder = arguments["folder"]?.stringValue else {
                return nil
            }
            let current = arguments["folder_identifier"]?.stringValue
            if arguments["dry_run"]?.boolValue == true {
                guard await movesAtRisk(note) else { return nil }
                return await single(tool, note, .move(folder: folder), folder: current, apply: nil)
            }
            let revision = arguments["revision_before"]?.stringValue ?? ""
            if revision.hasPrefix(Self.moveTokenPrefix) {
                return await single(tool, note, .move(folder: folder), folder: current, apply: revision)
            }
            guard await movesAtRisk(note) else { return nil }
            return failure(tool, code: "revision_conflict", message: Self.previewAgain)
        case "notes_preview_batch":
            guard let operation = Self.operation(arguments),
                let notes = arguments["notes"]?.arrayValue?.compactMap({ $0.objectValue }),
                await anyAtRisk(notes.compactMap { $0["identifier"]?.stringValue }, operation)
            else { return nil }
            return await batch(tool, entries: notes, operation: operation, apply: false)
        case "notes_apply_batch":
            guard let operation = Self.operation(arguments),
                let items = arguments["items"]?.arrayValue?.compactMap({ $0.objectValue })
            else { return nil }
            let prefix = Self.prefix(operation)
            let ours = items.filter { ($0["ifRevision"]?.stringValue ?? "").hasPrefix(prefix) }
            if ours.count == items.count { return await batch(tool, entries: items, operation: operation, apply: true) }
            if ours.isEmpty, !(await anyAtRisk(items.compactMap { $0["identifier"]?.stringValue }, operation)) {
                return nil
            }
            return failure(tool, code: "revision_conflict", message: Self.previewAgain)
        case "notes_workspace_mutate":
            guard let inner = arguments["tool"]?.stringValue, inner != tool, Self.tools.contains(inner),
                await wouldAnswer(inner, arguments["arguments"]?.objectValue ?? [:])
            else { return nil }
            return failure(
                tool,
                code: "attachments_at_risk",
                message:
                    "This change names a note that has attachments (or one iMCP+ could not check), which iMCP+ handles itself so that Notes doesn't lose them. Nothing was changed. Call \(inner) directly instead."
            )
        case "notes_run":
            let args = arguments["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
            // Every non-flag token after `move` is a candidate note: a value
            // flag (`--folder X`) puts the folder where a first-token parse
            // used to stop, and checking the note past it is what keeps the
            // scripting move (which loses attachments) from running. A folder
            // name never resolves to a note, so extra candidates cost a lookup.
            let candidates: [String] =
                args.firstIndex(of: "move").map { Array(args[($0 + 1)...].filter { !$0.hasPrefix("-") }) } ?? []
            var atRisk = false
            if args.prefix(3).contains("move"), !args.contains("--dry-run"), !args.contains("--dry_run") {
                for candidate in candidates where await movesAtRisk(candidate) {
                    atRisk = true
                    break
                }
            }
            guard atRisk else { return nil }
            return failure(
                tool,
                code: "attachments_at_risk",
                message:
                    "That note has attachments (or iMCP+ could not check), so it was not moved here. Use notes_move_reviewed or notes_move, which keep its attachments."
            )
        default:
            return nil
        }
    }

    static let previewAgain =
        "A note in this call has attachments now, and the preview was made before that. Preview the change again, then apply it."

    private static func operation(_ arguments: [String: Value]) -> Operation? {
        switch arguments["operation"]?.stringValue {
        case "trash": return .trash
        case "move": return arguments["folder"]?.stringValue.map { .move(folder: $0) }
        default: return nil
        }
    }

    private static func prefix(_ operation: Operation) -> String {
        if case .move = operation { return moveTokenPrefix }
        return tokenPrefix
    }

    /// Whether `intercept` would answer this call itself, for a call wrapped in `notes_workspace_mutate`.
    private func wouldAnswer(_ tool: String, _ arguments: [String: Value]) async -> Bool {
        switch tool {
        case "notes_preview_trash", "notes_trash":
            guard let uuid = arguments["note_uuid"]?.stringValue else { return false }
            return await attachmentCount(ofNote: uuid) != 0
        case "notes_move_reviewed":
            guard let note = arguments["note_id"]?.stringValue else { return false }
            return await movesAtRisk(note)
        case "notes_preview_batch", "notes_apply_batch":
            guard let operation = Self.operation(arguments) else { return false }
            let entries = (arguments["notes"] ?? arguments["items"])?.arrayValue?.compactMap(\.objectValue) ?? []
            return await anyAtRisk(entries.compactMap { $0["identifier"]?.stringValue }, operation)
        default:
            return false
        }
    }

    // MARK: - One note

    private func single(
        _ tool: String,
        _ note: String,
        _ operation: Operation,
        folder: String?,
        apply revision: String?
    ) async -> EngineResult {
        do {
            let receipt = try await handle(note, operation, folder: folder, apply: revision)
            return success(tool, receipt, card: await cardNote(note))
        } catch {
            return failure(tool, code: Self.code(of: error), message: error.localizedDescription)
        }
    }

    /// What one note's preview, trash or move reports.
    private func handle(
        _ note: String,
        _ operation: Operation,
        folder: String?,
        apply revision: String?
    ) async throws -> [String: Value] {
        let reference = try NotesOrganizeInput.validatedNoteReference(note)
        let resolved = try await mapper.resolve(reference, kind: .note)
        var receipt: [String: Value] = ["identifier": .string(note)]
        if let folder { receipt["folderIdentifier"] = .string(folder) }
        switch operation {
        case .trash:
            receipt["route"] = "notes_delete"
            guard let revision else {
                return try await plan(resolved, into: receipt, prefix: Self.tokenPrefix, message: Self.trashPlan)
            }
            let (_, snapshot) = try await NotesOrganizeTools.deleteReviewedNote(
                resolved.scriptID,
                expected: Self.expectedHash(revision, prefix: Self.tokenPrefix),
                runner: runner,
                attachmentGuard: attachmentGuard
            )
            receipt["status"] = "deleted"
            let after = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID)
            if let after { receipt["locationVerified"] = .bool(after.inRecentlyDeleted) }
            return trashChecked(receipt, snapshot)
        case .move(let destinationText):
            receipt["route"] = "notes_move"
            let destination = try await NotesOrganizeInput.resolvedMove(
                try NotesOrganizeInput.moveTarget(destinationText),
                account: nil,
                mapper: mapper,
                runner: runner
            )
            guard let revision else {
                return try await plan(resolved, into: receipt, prefix: Self.moveTokenPrefix, message: Self.movePlan)
            }
            let current = try await NotesOrganizeTools.fetchNote(resolved.scriptID, runner: runner)
            _ = try NotesContentHash.requireCurrentForDelete(
                current,
                expected: Self.expectedHash(revision, prefix: Self.moveTokenPrefix)
            )
            let (fields, snapshot) = try await NotesOrganizeTools.guardedMove(
                resolved,
                destination: destination,
                account: nil,
                runner: runner,
                attachmentGuard: attachmentGuard,
                recovery: recovery
            )
            guard fields.count >= 3 else { throw NotesWriteError.scriptFailed("Notes returned an unexpected answer") }
            receipt["status"] = "moved"
            receipt["scriptIdentifier"] = .string(fields[0])
            receipt["name"] = .string(fields[1])
            receipt["folder"] = .string(fields[2])
            return NotesOrganizeTools.backupFields(
                await movedFolderFields(receipt, note: fields[0], destination: destination.folderID),
                snapshot
            )
        }
    }

    /// A move's receipt names the folder the note is in now: `folderIdentifier` is the destination's UUID, and the
    /// folder the caller gave as the note's starting one becomes `previousFolderIdentifier`.
    ///
    /// The note is read again for its folder; when that fails, the destination's own id is used. When the
    /// destination's UUID can't be read, `folderIdentifier` is left out rather than naming the old folder.
    private func movedFolderFields(
        _ receipt: [String: Value],
        note: String,
        destination: String?
    ) async -> [String: Value] {
        var receipt = receipt
        if let previous = receipt.removeValue(forKey: "folderIdentifier") {
            receipt["previousFolderIdentifier"] = previous
        }
        let reread = try? await NotesOrganizeTools.fetchNote(note, runner: runner).folderID
        guard let folder = reread.flatMap({ $0.isEmpty ? nil : $0 }) ?? destination else { return receipt }
        receipt["folderScriptIdentifier"] = .string(folder)
        if let uuid = await mapper.uuids(forResultIDs: [folder])[folder] {
            receipt["folderIdentifier"] = .string(uuid)
        }
        return receipt
    }

    private static let trashPlan =
        "This note has attachments, so iMCP+ moves it to Recently Deleted with Notes' own delete, as the Notes app does, and then watches its attachments for a while and clears any mark Notes puts on them. Recover it with notes_recover, or Recover in the Notes app; it can be recovered for about 30 days."

    private static let movePlan =
        "This note has attachments, so iMCP+ moves it with notes_move's code: a note in Recently Deleted leaves through Notes' own recover code (notes_recover, which needs Private Notes features), and any other note has its attachments backed up first and checked afterwards."

    /// A preview: the token for the apply step, and how many attachments the note has.
    private func plan(
        _ resolved: NotesResolved,
        into receipt: [String: Value],
        prefix: String,
        message: String
    ) async throws -> [String: Value] {
        var receipt = receipt
        let note = try await NotesOrganizeTools.fetchNote(resolved.scriptID, runner: runner)
        let state = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID)
        receipt["status"] = "planned"
        receipt["revisionBefore"] = .string(prefix + (note.isPasswordProtected ? "locked" : note.contentHash))
        receipt["attachments"] = .int(state?.contentRows.count ?? note.attachmentCount)
        if let state { receipt["inRecentlyDeleted"] = .bool(state.inRecentlyDeleted) }
        receipt["message"] = .string(message)
        return receipt
    }

    private static func expectedHash(_ revision: String, prefix: String) -> String? {
        revision == prefix + "locked" ? nil : String(revision.dropFirst(prefix.count))
    }

    /// The trash receipt's account of the attachment check: what was read and when, not a promise about later.
    private func trashChecked(_ receipt: [String: Value], _ snapshot: NotesAttachmentSnapshot?) -> [String: Value] {
        guard let snapshot else { return receipt }
        var receipt = NotesOrganizeTools.backupFields(receipt, snapshot)
        let total = attachmentGuard.delays.reduce(Duration.zero, +).components
        let seconds = Double(total.seconds) + Double(total.attoseconds) / 1e18
        receipt["attachmentsCheckedAt"] = .string(ISO8601DateFormatter().string(from: Date()))
        if snapshot.warning == nil {
            var text =
                "iMCP+ read the note's \(snapshot.rows.count) attachments again for about \(String(format: "%.1f", seconds)) seconds after the delete, and none was missing or marked then. Notes' delete has marked a trashed note's attachments about 45 seconds later, which that check can't see."
            if snapshot.watchSeconds == nil {
                text +=
                    " If the note is restored with notes_recover, it clears Notes' marks; Recover in the Notes app may not."
            }
            receipt["attachmentsCheck"] = .string(text)
        }
        return receipt
    }

    // MARK: - A batch

    private func batch(
        _ tool: String,
        entries: [[String: Value]],
        operation: Operation,
        apply: Bool
    ) async -> EngineResult {
        var results: [Value] = []
        var items: [Value] = []
        var stopped = false
        for entry in entries {
            let uuid = entry["identifier"]?.stringValue ?? ""
            let folder = (apply ? entry["ifFolderIdentifier"] : entry["folderIdentifier"])?.stringValue
            if stopped {
                results.append(["identifier": .string(uuid), "status": "skipped", "code": "prior_item_indeterminate"])
                continue
            }
            do {
                var receipt = try await handle(
                    uuid,
                    operation,
                    folder: folder,
                    apply: apply ? entry["ifRevision"]?.stringValue : nil
                )
                receipt["identifier"] = .string(uuid)
                results.append(.object(receipt))
                if !apply, let revision = receipt["revisionBefore"] {
                    var item: [String: Value] = ["identifier": .string(uuid), "ifRevision": revision]
                    if let folder { item["ifFolderIdentifier"] = .string(folder) }
                    items.append(.object(item))
                }
            } catch {
                var receipt: [String: Value] = [
                    "identifier": .string(uuid), "status": "error", "code": .string(Self.code(of: error)),
                    "message": .string(error.localizedDescription),
                ]
                // A change that may have happened, or whose attachments can't be vouched for, stops the batch,
                // as the engine's does.
                if apply, !(error is NotesWriteError) {
                    receipt["indeterminate"] = true
                    stopped = true
                }
                results.append(.object(receipt))
            }
        }
        let failed = results.filter { $0.objectValue?["status"]?.stringValue == "error" }.count
        let skipped = results.filter { $0.objectValue?["status"]?.stringValue == "skipped" }.count
        var report: [String: Value] = [
            "status": .string(failed + skipped > 0 ? "partial" : apply ? "completed" : "planned"),
            "atomic": false, "results": .array(results),
            "succeeded": .int(results.count - failed - skipped), "failed": .int(failed), "skipped": .int(skipped),
        ]
        switch operation {
        case .trash: report["operation"] = "trash"
        case .move(let folder):
            report["operation"] = "move"
            report["folder"] = .string(folder)
        }
        if !apply { report["items"] = .array(items) }
        return envelope(tool, succeeded: true, result: .object(report), error: nil)
    }

    // MARK: - Attachments

    /// How many attachments with content the note has, or nil when that can't
    /// be read. Callers treat nil as at-risk, as `movesAtRisk` does: a trash
    /// the database can't check is not left to the engine's marking route,
    /// which is the loss this interceptor exists to avoid.
    private func attachmentCount(ofNote uuid: String) async -> Int? {
        guard let reference = try? NotesOrganizeInput.validatedNoteReference(uuid),
            let resolved = try? await mapper.resolve(reference, kind: .note),
            let state = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID)
        else { return nil }
        return state.contentRows.count
    }

    /// Whether a move of the note goes through iMCP: it has attachments, or the database can't be read to tell.
    /// A move that can't be checked is not left to the engine, whose scripting route is the one that loses them.
    private func movesAtRisk(_ note: String) async -> Bool {
        guard let reference = try? NotesOrganizeInput.validatedNoteReference(note) else { return false }
        let resolved: NotesResolved
        do {
            resolved = try await mapper.resolve(reference, kind: .note)
        } catch NotesWriteError.invalid(let message) where message.hasPrefix("no note has the ") {
            // Definitely not a note (e.g. a folder UUID passed to notes_run move).
            return false
        } catch {
            // Database unreadable or another lookup failure: fail closed so the engine's scripting move doesn't drop attachments.
            return true
        }
        guard let state = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID) else { return true }
        return !state.contentRows.isEmpty
    }

    private func anyAtRisk(_ uuids: [String], _ operation: Operation) async -> Bool {
        for uuid in uuids {
            switch operation {
            case .trash: if await attachmentCount(ofNote: uuid) != 0 { return true }
            case .move: if await movesAtRisk(uuid) { return true }
            }
        }
        return false
    }

    // MARK: - Results

    /// The note as the widget's note card draws it, read again after the call: a trashed note shows in
    /// Recently Deleted, a moved one in its new folder. Nil when it can't be read or is locked.
    private func cardNote(_ note: String) async -> [String: Value]? {
        guard let read = try? await NotesOrganizeTools.fetchNote(note, runner: runner), !read.isPasswordProtected
        else { return nil }
        let body = read.plainText.replacingOccurrences(of: "\u{FFFC}", with: "[attachment]")
        return [
            "title": .string(read.title), "folder": .string(read.folder), "account": .string(read.account),
            "identifier": .string(note), "markdown": .string(String(body.prefix(40_000))),
        ]
    }

    private static func code(of error: Error) -> String {
        if let write = error as? NotesWriteError, case .stale = write { return "revision_conflict" }
        if error is NotesAttachmentGuardError { return "attachments_lost" }
        return "change_failed"
    }

    /// The engine's envelope. `profile` and `card` are the hints the engine adds for its widget, so the result draws
    /// as the engine's own would: a note row card, or the note itself.
    private func envelope(
        _ tool: String,
        succeeded: Bool,
        result: Value,
        error: String?,
        profile: String = "semanticResult",
        card: [String: Value]? = nil
    ) -> EngineResult {
        var structured: [String: Value] = [
            "tool": .string(tool), "exitCode": .int(succeeded ? 0 : 1), "succeeded": .bool(succeeded),
            "result": result, "stdout": "", "stderr": "", "durationSeconds": .double(0), "truncated": false,
            "profile": .string(profile),
        ]
        if let error { structured["error"] = .string(error) }
        var hints: [String: Value] = ["profile": .string(profile)]
        if let card { hints["note"] = .object(card) }
        let value = Value.object(structured)
        let text = (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        // The widget key comes from the Notes engine's description, so no engine name lives in iMCP+.
        let meta: [String: Value] =
            (widgetMetaKey ?? EngineCatalog.shared.widgetMetaKey(for: EngineCatalog.notesEngine))
            .map { [$0: .object(hints)] } ?? [:]
        return EngineResult(
            content: [["type": "text", "text": .string(text)]],
            structuredContent: value,
            isError: !succeeded,
            meta: meta
        )
    }

    private func success(_ tool: String, _ result: [String: Value], card: [String: Value]? = nil) -> EngineResult {
        envelope(tool, succeeded: true, result: .object(result), error: nil, profile: "noteRows", card: card)
    }

    private func failure(_ tool: String, code: String, message: String) -> EngineResult {
        envelope(
            tool,
            succeeded: false,
            result: ["status": "error", "code": .string(code), "message": .string(message)],
            error: message
        )
    }
}
