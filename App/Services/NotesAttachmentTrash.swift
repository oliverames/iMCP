import Foundation
import MCP

/// Moves a note that has attachments to Recently Deleted for the Notes engine's trash tools.
///
/// The engine's own trash goes through a private route that makes Notes mark every attachment of the note for
/// deletion about 9 to 25 seconds later, and Notes removes the marked rows when it quits. Notes' own delete,
/// which `notes_delete` uses, leaves them alone. So when a call of `notesctl_preview_trash`, `notesctl_trash`,
/// `notesctl_preview_batch` or `notesctl_apply_batch` (trash) names a note that has attachments, iMCP answers it
/// here with the same code as `notes_delete`, and the answer has the engine's shape: the same envelope
/// (`tool`, `exitCode`, `succeeded`, `result`, ...), `revisionBefore` and `items` in a preview, and a status per
/// note. The client never sees a refusal for a note with attachments.
///
/// The app does this, not the engine, because the engine runs in the helper and can't send Apple events in the
/// app's name. Every other call goes to the engine unchanged, and the engine still refuses a trash of a note with
/// attachments if one gets past this (for example when the Notes database can't be read).
///
/// A preview that reaches here gives each note a `revisionBefore` of `imcp-notes-delete-v1:` and the hash of
/// the note's text, so the apply step is refused if the note changed in between, as the engine's is. A batch is
/// handled whole when any note in it has attachments, so that its previewed `items` all belong to one route.
struct NotesAttachmentTrash: Sendable {
    static let tokenPrefix = "imcp-notes-delete-v1:"
    static let lockedToken = tokenPrefix + "locked"
    static let tools: Set<String> = [
        "notesctl_preview_trash", "notesctl_trash", "notesctl_preview_batch", "notesctl_apply_batch",
    ]

    let mapper: any NotesIDMapping
    let runner: any NotesScriptRunning
    let attachmentGuard: NotesAttachmentGuard

    /// The result of the call, or nil when the engine should run it.
    func intercept(tool: String, arguments: [String: Value]) async throws -> EngineResult? {
        switch tool {
        case "notesctl_preview_trash":
            guard let uuid = arguments["note_uuid"]?.stringValue, await attachmentCount(ofNote: uuid) > 0 else {
                return nil
            }
            return await single(tool, uuid, folder: arguments["folder_identifier"]?.stringValue, apply: nil)
        case "notesctl_trash":
            guard let uuid = arguments["note_uuid"]?.stringValue else { return nil }
            let revision = arguments["revision_before"]?.stringValue ?? ""
            if revision.hasPrefix(Self.tokenPrefix) {
                return await single(tool, uuid, folder: arguments["folder_identifier"]?.stringValue, apply: revision)
            }
            // A preview that the engine made, for a note that has attachments by now.
            guard await attachmentCount(ofNote: uuid) > 0 else { return nil }
            return Self.failure(tool, code: "revision_conflict", message: Self.previewAgain)
        case "notesctl_preview_batch":
            guard arguments["operation"]?.stringValue == "trash",
                let notes = arguments["notes"]?.arrayValue?.compactMap({ $0.objectValue }),
                await anyHasAttachments(notes.compactMap { $0["identifier"]?.stringValue })
            else { return nil }
            return await batch(tool, entries: notes, apply: false)
        case "notesctl_apply_batch":
            guard arguments["operation"]?.stringValue == "trash",
                let items = arguments["items"]?.arrayValue?.compactMap({ $0.objectValue })
            else { return nil }
            let ours = items.filter { ($0["ifRevision"]?.stringValue ?? "").hasPrefix(Self.tokenPrefix) }
            if ours.count == items.count { return await batch(tool, entries: items, apply: true) }
            if ours.isEmpty, !(await anyHasAttachments(items.compactMap { $0["identifier"]?.stringValue })) {
                return nil
            }
            return Self.failure(tool, code: "revision_conflict", message: Self.previewAgain)
        default:
            return nil
        }
    }

    static let previewAgain =
        "A note in this call has attachments now, and the preview was made before that. Preview the trash again, then apply it."

    // MARK: - One note

    private func single(_ tool: String, _ uuid: String, folder: String?, apply revision: String?) async -> EngineResult
    {
        do {
            let receipt = try await trash(uuid: uuid, folder: folder, apply: revision)
            return Self.success(tool, receipt)
        } catch {
            return Self.failure(tool, code: Self.code(of: error), message: error.localizedDescription)
        }
    }

    /// What one note's preview or trash reports.
    private func trash(uuid: String, folder: String?, apply revision: String?) async throws -> [String: Value] {
        let reference = try NotesOrganizeInput.validatedNoteReference(uuid)
        let resolved = try await mapper.resolve(reference, kind: .note)
        var receipt: [String: Value] = [
            "identifier": .string(uuid), "route": "notes_delete",
        ]
        if let folder { receipt["folderIdentifier"] = .string(folder) }
        guard let revision else {
            let note = try await NotesOrganizeTools.fetchNote(resolved.scriptID, runner: runner)
            let count = (try? await attachmentGuard.reader.state(ofNote: resolved.scriptID))?.contentRows.count ?? 0
            receipt["status"] = "planned"
            receipt["revisionBefore"] = .string(
                note.isPasswordProtected ? Self.lockedToken : Self.tokenPrefix + note.contentHash
            )
            receipt["attachments"] = .int(count)
            receipt["message"] =
                "This note has attachments, so iMCP moves it to Recently Deleted with Notes' own delete, as the Notes app does. Recover it with notes_recover, or Recover in the Notes app, which restore its attachments; it can be recovered for about 30 days."
            return receipt
        }
        let hash = String(revision.dropFirst(Self.tokenPrefix.count))
        let expected = revision == Self.lockedToken ? nil : hash
        let (_, snapshot) = try await NotesOrganizeTools.deleteReviewedNote(
            resolved.scriptID,
            expected: expected,
            runner: runner,
            attachmentGuard: attachmentGuard
        )
        receipt["status"] = "deleted"
        let after = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID)
        if let after { receipt["locationVerified"] = .bool(after.inRecentlyDeleted) }
        if let snapshot {
            receipt["attachmentsPreserved"] = true
            receipt["attachmentsChecked"] = .int(snapshot.rows.count)
            receipt["attachmentBackup"] = .string(snapshot.backup.path)
        }
        return receipt
    }

    // MARK: - A batch

    private func batch(_ tool: String, entries: [[String: Value]], apply: Bool) async -> EngineResult {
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
                var receipt = try await trash(
                    uuid: uuid,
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
                // A trash that may have happened, or whose attachments can't be vouched for, stops the batch,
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
            "operation": "trash", "atomic": false, "results": .array(results),
            "succeeded": .int(results.count - failed - skipped), "failed": .int(failed), "skipped": .int(skipped),
        ]
        if !apply { report["items"] = .array(items) }
        return Self.success(tool, report)
    }

    // MARK: - Attachments

    /// How many attachments with content the note has, or 0 when that can't be read: the engine's own check then decides.
    private func attachmentCount(ofNote uuid: String) async -> Int {
        guard let reference = try? NotesOrganizeInput.validatedNoteReference(uuid),
            let resolved = try? await mapper.resolve(reference, kind: .note),
            let state = try? await attachmentGuard.reader.state(ofNote: resolved.scriptID)
        else { return 0 }
        return state.contentRows.count
    }

    private func anyHasAttachments(_ uuids: [String]) async -> Bool {
        for uuid in uuids where await attachmentCount(ofNote: uuid) > 0 { return true }
        return false
    }

    // MARK: - Results

    private static func code(of error: Error) -> String {
        if let write = error as? NotesWriteError, case .stale = write { return "revision_conflict" }
        if error is NotesAttachmentGuardError { return "attachments_lost" }
        return "delete_failed"
    }

    private static func envelope(_ tool: String, succeeded: Bool, result: Value, error: String?) -> EngineResult {
        var structured: [String: Value] = [
            "tool": .string(tool), "exitCode": .int(succeeded ? 0 : 1), "succeeded": .bool(succeeded),
            "result": result, "stdout": "", "stderr": "", "durationSeconds": .double(0), "truncated": false,
        ]
        if let error { structured["error"] = .string(error) }
        let value = Value.object(structured)
        let text = (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return EngineResult(
            content: [["type": "text", "text": .string(text)]],
            structuredContent: value,
            isError: !succeeded,
            meta: nil
        )
    }

    private static func success(_ tool: String, _ result: [String: Value]) -> EngineResult {
        envelope(tool, succeeded: true, result: .object(result), error: nil)
    }

    private static func failure(_ tool: String, code: String, message: String) -> EngineResult {
        envelope(
            tool,
            succeeded: false,
            result: ["status": "error", "code": .string(code), "message": .string(message)],
            error: message
        )
    }
}
