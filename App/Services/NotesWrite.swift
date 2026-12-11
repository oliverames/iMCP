import Foundation
import TopoText

/// The Notes service's tools that change the Notes app.
///
/// Reading and changing use different routes:
/// notes are read from the database with TopoText, which never writes to it,
/// and a new note or folder is made through the Notes app's own scripting interface,
/// so Notes stores it as it stores anything else that it makes.
/// `notes_update` and `notes_append` also edit an existing note through scripting, which sets the
/// whole HTML body and so drops checklist state, native tags, tables, link previews, and attachments
/// without an error. A note that has any of these, or is shared (`NotesRewriteGuard`), goes through
/// `notes_edit`'s native path instead while Private Notes features are on (`NotesRichRewrite`), and is refused otherwise;
/// `notes_append_rich` also adds text to such a note through Notes' own editor.
///
/// The two routes name a note differently, so every tool takes either id and returns both
/// (`NotesIDMapper`).
///
/// The tools change things, so they are offered only while "Allow tools that make changes" is on for Notes
/// (see `ServiceWrites`), which starts off.
extension NotesService {
    var tools: [Tool] {
        let attachmentGuard = NotesAttachmentGuard.live(reader: attachmentReader)
        // An explicit `return` below turns off the protocol's result builder.
        let ownTools: [Tool] =
            readTools
            + NotesWriteTools.tools(
                runner: AppleNotesScriptRunner(),
                mapper: idMapper
            )
            + NotesOrganizeTools.tools(
                isEnabled: { NotesWriteTools.isEnabledInSettings },
                runner: AppleNotesScriptRunner(),
                downloadsGrant: NotesDownloadsGrant(),
                attachmentLocator: { identifier in
                    try await NotesService.shared.locateAttachment(identifier: identifier)
                },
                mapper: idMapper,
                traitLookup: { try await NotesService.shared.traits(ofScriptedNote: $0) },
                linkCardLookup: { try await NotesService.shared.linkCards(ofScriptedNote: $0) },
                exportAssetLookup: { try await NotesService.shared.exportAssets(ofScriptedNote: $0) },
                templateRecordLookup: { try await NotesService.shared.templateRecord(ofScriptedNote: $0) },
                attachmentGuard: attachmentGuard,
                recovery: LiveNotesRecovery(runner: AppleNotesScriptRunner(), attachmentGuard: attachmentGuard),
                rich: .live,
                folderEngine: .catalog(EngineCatalog.shared),
                folderTree: folderTreeReader
            )
            + NotesPrivateTools.tools(editor: NotesTopoEditing(), attachmentGuard: attachmentGuard)
            + NotesParagraphLinkTools.tools
        // `notes_delete_folder` deletes folders through the Notes engine, which no current
        // build bundles, so it isn't offered until a build carries that engine again.
        // Its definition and write-tool name stay, and a stale call is refused in
        // `ServerController` (see `EngineCatalog.engineGatedRefusal(for:)`).
        let own =
            EngineCatalog.shared.isBundled(EngineCatalog.notesEngine)
            ? ownTools
            : ownTools.filter { $0.name != "notes_delete_folder" }
        // The workspace dispatcher (`notes_mutate_workspace`) runs the
        // native tools above directly — never an engine tool, and never
        // itself — so its provider sees this list and nothing else.
        let mutateTool = NotesWorkspaceMutateTools.tool(toolsProvider: { own })
        let mapper = idMapper
        let read: NoteCard.Reader = { id, fromDatabase in
            if fromDatabase { return await NotesService.shared.cardPage(id: id) }
            guard let reference = try? NotesOrganizeInput.validatedNoteReference(id),
                let resolved = try? await mapper.resolve(reference, kind: .note),
                let note = try? await NotesOrganizeTools.fetchNote(resolved.scriptID, runner: AppleNotesScriptRunner()),
                !note.isPasswordProtected
            else { return nil }
            return NoteCard.page(title: note.title, html: note.bodyHTML, folder: note.folder, account: note.account)
        }
        // Final step (engines#10): no Notes engine tools are appended any more. The companions
        // ride along as before — `notes_attach_clipboard` is iMCP's own tool, not the engine's.
        return own.map { NoteCard.readingBack($0, read: read) }
            + [workspaceQueryTool, mutateTool]
            + EngineCatalog.shared.companionTools(for: EngineCatalog.notesEngine)
    }

    var writesEnabledByDefault: Bool { false }
}

/// Plans `notes_edit` with TopoText's `NoteEditor`, which reads and returns bytes and writes nothing.
struct NotesTopoEditing: NotesEditing {
    func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data {
        // As the database stores it: an older note's UUID is lowercase, and TopoText compares it exactly.
        let stored = await NotesService.shared.storedIdentifier(noteIdentifier, kind: .note)
        guard let id = TopoText.Note.ID(stored) else {
            throw NotesPrivate.Failure(code: "bridge_failed", message: "The note's identifier was not a UUID.")
        }
        let note = try await NotesService.shared.noteForEditing(id)
        return try NoteEditor().edit(data, of: note, applying: edits)
    }
}

// In the app only: NotesTopoEditing is not part of the test target.
extension NotesRichRewrite {
    static let live = NotesRichRewrite(
        isEnabled: { NotesPrivate.isEnabled(defaults: .standard) },
        paragraphCount: { id in
            let result = try await NotesPrivate.perform(
                NotesPrivate.Request(action: "structure", args: ["id": id, "paragraphs": true])
            )
            guard let paragraphs = result["paragraphs"] as? [Any] else {
                throw NotesWriteError.scriptFailed("The NotesShared bridge gave no paragraphs for the note")
            }
            return paragraphs.count
        },
        edit: { arguments in
            try await NotesPrivate.run(tool: NotesEdit.toolName, arguments: arguments, editor: NotesTopoEditing())
        }
    )
}
