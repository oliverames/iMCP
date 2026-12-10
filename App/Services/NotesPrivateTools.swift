import Foundation
import JSONSchema
import MCP
import OrderedCollections

/// The private Notes tools, built on Apple's unsupported NotesShared framework.
/// They follow the "Private Notes features" setting (on by default), and the ones that
/// change a note also need "Allow tools that make changes".
/// While "Allow tools that make changes" is off, a tool that both reads and changes is offered as a read-only tool
/// that has only its reading actions (`NotesPrivate.readActions`).
/// Note ids are the ones the other Notes tools return (`x-coredata://…/ICNote/pN`).
enum NotesPrivateTools {
    private static let idHelp =
        "Note id from notes_get, notes_list_recent, notes_fetch, or notes_create (x-coredata://…/ICNote/pN), or the note's UUID"

    private static let hashHelp: JSONSchema =
        .string(
            description:
                "The contentHash that notes_get returned for the note. The change is refused if the note changed since. Checking it reads the note through the Notes app"
        )

    private static let folderGuardHelp =
        "Refuse the change unless the note is still in this folder, by its @id or x-coredata:// id from notes_folders (the Notes engine's folder_identifier guard)"

    private static let smartFolderQuerySchema: JSONSchema =
        .anyOf([
            .object(
                description: "The Notes smart-folder query, as an object",
                properties: [:],
                additionalProperties: true
            ),
            .string(description: "The query as JSON text"),
        ])

    /// `UserDefaults` is thread safe, so a tool's closure may keep the one it was made with.
    private struct Settings: @unchecked Sendable {
        let defaults: UserDefaults
    }

    private static func make(
        name: String,
        title: String,
        description: String,
        properties: OrderedDictionary<String, JSONSchema>,
        required: [String] = [],
        readOnly: Bool = false,
        destructive: Bool = false,
        defaults: UserDefaults = .standard,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> Tool {
        var description = description
        var properties = properties
        let reads = NotesPrivate.readActions[name]
        // Whether this definition offers only the reading actions of a tool that can also change things.
        // notes_edit has one: a dry run. So do the pin, rich-append and smart-folder-delete tools:
        // `isWrite` already counts their dry runs as reads, so they offer the same way (the
        // handler-side gate below refuses an actual change), instead of vanishing from the
        // list and refusing previews while writes are off.
        let dryRunOnlyTools: Set<String> = ["notes_pin", "notes_append_rich", "notes_delete_smart_folder"]
        let readsOnly =
            (reads != nil || name == NotesEdit.toolName || dryRunOnlyTools.contains(name))
            && !NotesWriteTools.writesEnabled(in: defaults)
        if readsOnly, let reads {
            properties["action"] = actions(reads)
            description +=
                " \"Allow tools that make changes\" is off, so only \(reads.joined(separator: " and ")) can be used now."
        } else if readsOnly {
            description +=
                " \"Allow tools that make changes\" is off, so only a dry run (dryRun: true) can be used now."
        }
        let settings = Settings(defaults: defaults)
        return Tool(
            name: name,
            description: description,
            inputSchema: .object(
                properties: properties,
                required: required,
                additionalProperties: false
            ),
            annotations: .init(
                title: title,
                readOnlyHint: readOnly || readsOnly,
                destructiveHint: destructive && !readsOnly,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let plain = try NotesPrivateArguments.plain(arguments)
            // The write gate let this definition through as a reader,
            // so it changes nothing, whatever the setting says by now.
            if readsOnly, NotesPrivate.isWrite(tool: name, arguments: plain) {
                throw WritesDisabledError(tool: name)
            }
            let result = try await NotesPrivate.run(
                tool: name,
                arguments: plain,
                defaults: settings.defaults,
                editor: editor,
                attachmentGuard: attachmentGuard
            )
            if name == "notes_create_markdown", let markdown = plain["markdown"] as? String {
                let page = NoteCard.page(
                    markdown: markdown,
                    title: plain["title"] as? String,
                    folder: plain["folder"] as? String,
                    account: plain["account"] as? String
                )
                NoteCard.show(page, status: "Created")
            }
            if NotesPrivate.isWrite(tool: name, arguments: plain) {
                NotesUploadNudge.shared.noteWritten(
                    ids: NotesUploadNudge.noteIDs(in: [plain, result] as [Any], keys: NotesUploadNudge.privateNoteKeys)
                )
            }
            return try NotesPrivateArguments.value(result)
        }
    }

    private static func actions(_ names: [String]) -> JSONSchema {
        .string(description: "What to do", enum: names.map { .string($0) })
    }

    /// The tools, for the Notes service to append to its own. `editor` plans `notes_edit` with TopoText.
    /// `attachmentGuard` reads and saves a note's attachment rows for `notes_recover`, `notes_edit` and `notes_table`.
    static func tools(editor: any NotesEditing, attachmentGuard: NotesAttachmentGuard = .unreadable) -> [Tool] {
        all(defaults: .standard, editor: editor, attachmentGuard: attachmentGuard)
    }

    /// The tools as `defaults` has them. "Allow tools that make changes" decides what the mixed tools offer.
    static func all(
        defaults: UserDefaults,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> [Tool] {
        [
            statusTool(defaults: defaults),
            structure(defaults: defaults), tags(defaults: defaults), pin(defaults: defaults),
            checklist(defaults: defaults), table(defaults: defaults, attachmentGuard: attachmentGuard),
            link(defaults: defaults), storedTranscript(defaults: defaults), drawings(defaults: defaults),
            syncNudge(defaults: defaults), syncPush(defaults: defaults),
            appendRich(defaults: defaults), createMarkdown(defaults: defaults),
            edit(defaults: defaults, editor: editor, attachmentGuard: attachmentGuard),
            recover(defaults: defaults, attachmentGuard: attachmentGuard),
            createSmartFolder(defaults: defaults), deleteSmartFolder(defaults: defaults),
        ]
    }

    static func recover(defaults: UserDefaults, attachmentGuard: NotesAttachmentGuard = .unreadable) -> Tool {
        make(
            name: NotesRecover.toolName,
            title: "Recover Note",
            description:
                "Take a note out of Recently Deleted and put it back in a folder, using Notes' own recover code, so its attachments (images, files, link cards, scans) are kept. notes_move would lose them: Notes marks the attachments of a note that another program moves out of Recently Deleted and removes them when it quits. The note goes to folder (written as Parent/Child, or an x-coredata:// folder id from notes_folders) in its own account, or to its account's default folder. The attachments' details are saved first (attachmentBackup), any mark for deletion on them is cleared, and iMCP+ reads them for about half a minute afterwards, clearing a mark that comes back; an error says if one is missing or still marked, and then Notes must not be quit. Takes about 30 seconds for a note with attachments. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "id": .string(description: idHelp),
                "folder": .string(
                    description:
                        "The folder to put the note in, written as Parent/Child, or its x-coredata:// id. Its account's default folder when left out"
                ),
                "account": .string(description: "Account name, to choose among folders with the same name"),
                "expectedContentHash": hashHelp,
            ],
            required: ["id"],
            destructive: false,
            defaults: defaults,
            attachmentGuard: attachmentGuard
        )
    }

    /// How the private Notes tools stand, without reading any note: whether the Notes store opens,
    /// whether every private selector this macOS needs is present, and which native features are live.
    /// Unlike the other private tools it answers while Private Notes features is off, and says so in
    /// helpers.private.ready and the features' reasons.
    static func statusTool(defaults: UserDefaults) -> Tool {
        let settings = Settings(defaults: defaults)
        return Tool(
            name: "notes_status",
            description:
                "Report how the private Notes tools stand, without reading any note: whether the Notes store opens, whether this Mac's private Notes selectors are all present, and which native features (deep edits, tags, smart folders, links, drawings) are available, with a reason for each that is not. This is iMCP+'s own answer to the engine's doctor and capabilities tools, which it replaces.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: "Notes Status", readOnlyHint: true, openWorldHint: false)
        ) { _ in
            let bridge = try await NotesPrivate.perform(NotesPrivate.Request(action: "status", args: [:]))
            return try Value(
                jsonObject: NotesPrivate.statusReport(
                    bridge,
                    privateEnabled: NotesPrivate.isEnabled(defaults: settings.defaults)
                )
            )
        }
    }

    static func structure(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_structure",
            title: "Read Note Structure",
            description:
                "Read a note's native structure from Notes itself: pinned state, native tags, checklist items with their done state, tables with their cells, links to other notes, drawings and Paper attachments (kind drawing and paper in objects; read their strokes and SVG with notes_list_drawings), and (with blocks) every paragraph with its style (title, heading, subheading, body, monospaced, bulleted, dashed, numbered, checklist). Also returns the note's notes:// link and cloudSync, the note's upload state as Notes holds it on this Mac (read only, never forces a sync): notePending, attachmentsPending (a count, inline tags and note links included), everPushed (the note has a server record), inICloudAccount, and uploadPending (true while the note or an attachment waits to upload). After an edit, call this again until uploadPending is false and confirm the upload; any value that can't be read is \"unknown\", not a guess. Password protected notes are refused. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "blocks": .boolean(description: "Also return every paragraph as a typed block", default: false),
                "paragraphs": .boolean(
                    description:
                        "Also return a paragraphs list numbered the way notes_edit counts them: index, style, text (cut at 200 characters, U+FFFC marks an attachment), hasAttachment, links, and checked for checklist items. Use it to find indexes for notes_edit",
                    default: false
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func tags(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_native_tags",
            title: "Native Note Tags",
            description:
                "Read or change a note's real native tags (the tag chips Notes keeps, not plain #text). Actions: list (the tags of one note with id, the tags used in a folder with folder, or the account-wide inventory with neither), add, remove (only that note's tags; tag definitions stay), and replace (ids or id, old, new: adds the new tag, reads it back, then removes the old one). Tags are single words with or without a leading #. Pass expectedContentHash (or expectedContentHashes for replace on several notes) to refuse a change to a note that changed since it was read. add and remove also take the guarded two-step: with dryRun nothing is written and the result carries revisionBefore (binding the note, its folder, its text hash, and a digest of the change's own arguments), and passing it back applies only if all still match and the arguments are the previewed ones; a dry run works while Allow tools that make changes is off. Changes are verified by reading the tags back. Changes need Allow tools that make changes.",
            properties: [
                "action": actions(["list", "add", "remove", "replace"]),
                "id": .string(description: idHelp),
                "ids": .array(description: "Notes to change, for replace (up to 100)", items: .string()),
                "folder": .string(description: "Folder, written as Parent/Child, for list"),
                "account": .string(description: "Account name, to choose among folders with the same name"),
                "tags": .array(description: "Tag names for add and remove", items: .string()),
                "old": .string(description: "Tag to remove, for replace"),
                "new": .string(description: "Tag to add, for replace"),
                "expectedContentHash": hashHelp,
                "expectedContentHashes": .object(
                    description:
                        "For replace on several notes: each note's contentHash from notes_get, keyed by its id as given in ids. Covers every note; the whole call is refused if one changed",
                    additionalProperties: .schema(.string())
                ),
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(
                    description:
                        "add and remove: preview the change without writing; the result carries revisionBefore for the real change",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this add or remove returned; the change is refused unless the note, its folder, its text, and its previewed arguments still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static func pin(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_pin",
            title: "Pin or Unpin Note",
            description:
                "Pin a note to the top of its list or unpin it, without touching its text. Pass expected_pinned to refuse the change if the note is not in the state you last saw, or expectedContentHash to refuse it if the note's text changed since you read it. With dryRun, nothing is written and the result carries revisionBefore (binding the note, its folder, its text, and the pinned state it read, as currentlyPinned); passing it back applies the pin only if all still match. Verified by reading the state back. Needs Allow tools that make changes; a dry run writes nothing and works while they are off.",
            properties: [
                "id": .string(description: idHelp),
                "pinned": .boolean(description: "true to pin, false to unpin"),
                "expected_pinned": .boolean(
                    description: "The pinned state you last read; the call is refused if it differs"
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(
                    description: "Preview the pin change without writing; the result carries revisionBefore",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this pin returned; the change is refused unless the note, its folder, its text, and its pinned state still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
            ],
            required: ["id", "pinned"],
            defaults: defaults
        )
    }

    static func checklist(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_checklist",
            title: "Note Checklist",
            description:
                "Work with a note's real checklist items (the tappable circles in Notes). Actions: get (every item with its done state), add (append 1 to 128 one-line items at the end, or with replace: true first remove the existing items and put the new list where the first one was; existing text and styles are otherwise untouched, and an item that holds a tag, link, or attachment refuses a replace; web and mail addresses in the items become tappable links unless linkify is false), and set (mark one item done or not done, chosen by index from 0 or by its exact text). Pass expectedContentHash to add or set to refuse the change if the note changed since it was read, or dryRun: with it nothing is written and the result carries revisionBefore (binding the note, its folder, its text hash, and a digest of the change's own arguments), and passing it back applies only if all still match and the arguments are the previewed ones; a dry run of set also refuses a missing or ambiguous item, or an index past the last item, before anything is minted; a dry run works while Allow tools that make changes is off. Verified by reading the checklist back. add and set need Allow tools that make changes.",
            properties: [
                "action": actions(["get", "add", "set"]),
                "id": .string(description: idHelp),
                "items": .array(description: "One-line item texts, for add", items: .string()),
                "done": .boolean(
                    description: "For add, whether the new items start done (default false). For set, the state to set"
                ),
                "index": .integer(
                    description: "Checklist item number counted from 0, as get returns it, for set"
                ),
                "text": .string(description: "Exact item text, for set, when index is not used"),
                "linkify": .boolean(
                    description:
                        "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep them as plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "replace": .boolean(
                    description:
                        "For add: remove the existing checklist items first and put the new list where the first one was (default false, append)",
                    default: false
                ),
                "dryRun": .boolean(
                    description:
                        "add and set: preview the change without writing; the result carries revisionBefore (for add, with the new items and whether they replace)",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this add or set returned; the change is refused unless the note, its folder, its text, and its previewed arguments still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    /// `attachmentGuard` backs the note's attachment rows up before an edit to an existing table.
    static func table(defaults: UserDefaults, attachmentGuard: NotesAttachmentGuard = .unreadable) -> Tool {
        make(
            name: "notes_table",
            title: "Note Table",
            description:
                "Work with a note's native tables. Actions: get (every table with its cells), create (append a new native table from rectangular rows of one-line strings, 1 to 1000 rows of 1 to 100 cells), append_rows (add rows after the last row of an existing table), insert_rows (add rows before row at, from 0), and set_cell (change one cell's text; empty clears it). append_rows and insert_rows take rows with exactly as many cells as the table has columns. The three edits name the table by table (its number among the note's tables, from 0 in text order; default 0) or attachment (its identifier from notes_structure), need expectedContentHash from notes_get (or revisionBefore from a dry run, which also binds the table), go through Notes' own table code, back up the table's cells first (tableBackup), and read every cell and the note's text back (verified); they return the new contentHash. Pass dryRun: true to an edit to see the table before and after without saving, or to create to preview it (with its row and column counts, after the rows' shape is checked: at most 1000 rows of at most 100 equal-length cells) without writing: both results carry revisionBefore, binding the note and its folder and its text hash, and for create also a digest of the rows, and passing it back applies only if all still match. Addresses in cells become links unless linkify is false. Pass expectedContentHash to create to refuse the change if the note changed since it was read, and folderIdentifier to refuse it unless the note is still in that folder. Every change needs Allow tools that make changes; a dry run of create works while they are off.",
            properties: [
                "action": actions(["get", "create", "append_rows", "insert_rows", "set_cell"]),
                "id": .string(description: idHelp),
                "rows": .array(
                    description:
                        "create, append_rows, insert_rows: cell text, row by row; every row the same length; no tabs or line breaks",
                    items: .array(items: .string())
                ),
                "table": .integer(
                    description:
                        "append_rows, insert_rows, set_cell: which table, by its number among the note's tables, from 0 in text order (default 0)",
                    minimum: 0
                ),
                "attachment": .string(
                    description:
                        "append_rows, insert_rows, set_cell (instead of table): the table's identifier (objects[].identifier from notes_structure)"
                ),
                "at": .integer(description: "insert_rows: the row the new rows go before, from 0", minimum: 0),
                "row": .integer(description: "set_cell: the cell's row, from 0", minimum: 0),
                "column": .integer(description: "set_cell: the cell's column, from 0", minimum: 0),
                "text": .string(description: "set_cell: the cell's new text, on one line (empty clears it)"),
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(
                    description:
                        "create: preview the table without writing, carrying revisionBefore. append_rows, insert_rows, set_cell: describe the change and save nothing",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this create or edit returned; the change is refused unless the note, its folder, its text, and (for a create, its previewed rows; for an edit, its table) still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
                "linkify": .boolean(
                    description:
                        "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep them as plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
            ],
            required: ["action", "id"],
            defaults: defaults,
            attachmentGuard: attachmentGuard
        )
    }

    static func link(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_link",
            title: "Note Links",
            description:
                "Links between notes, and web links. Actions: get (the note's real notes://showNote link, which opens it in Notes on Mac and iPhone), list (the links to other notes inside a note), insert (add a native link chip to another note at the end of the note; label sets the visible text; afterMatch, a whole paragraph's text, puts it right after that paragraph instead), insert_section (add a section-link chip naming one heading or paragraph of a note: target defaults to this note, heading its text or paragraphId its UUID, neither its first heading; position end (default) or below_title puts it under any existing section chips; clearExistingSectionLinks first removes the note's section-link chips; a target other than this note needs targetFolderIdentifier), and insert_url (append a web address to the end of the note on its own line, or with card false and afterMatch right after that paragraph). insert_url makes a link card, with the page's title, summary, and picture, like the one Notes makes when a link is pasted. iMCP+ fetches the preview from the web (about 10 seconds at most) and, when it can't, or when card is false, adds the address as a text that is a tappable link, and says so in cardNote. The card goes at the end of the note, not inside a paragraph; to link words inside text, write the address in the text (the other Notes write tools link it). Pass expectedContentHash to a change to refuse it if the note (not the target) changed since it was read, folderIdentifier to refuse it unless the note is still in that folder, or dryRun: with it nothing is written and the result carries revisionBefore (binding the note, its folder, its text hash, and a digest of the change's own arguments; a section link into another note also binds that note's folder and text), and passing it back applies only if all still match and the arguments are the previewed ones. A dry run resolves its note-dependent targets before minting: the after-match paragraph, a section link's target note, its folder, and its heading or paragraph, refusing a missing or ambiguous one up front; a dry run works while Allow tools that make changes is off. Changes are verified by reading the result back and need Allow tools that make changes.",
            properties: [
                "action": actions(["get", "list", "insert", "insert_url", "insert_section"]),
                "id": .string(description: idHelp),
                "target": .string(
                    description:
                        "The note to link to, for insert, or the note whose section insert_section names (default: this note). Same forms as id"
                ),
                "label": .string(
                    description:
                        "Visible text of the link, for insert (default: the target's title), or for insert_url's plain link (default: the address)"
                ),
                "url": .string(description: "The http or https address, for insert_url"),
                "card": .boolean(
                    description:
                        "For insert_url: make a link card (default true). false adds a line of text that is a link",
                    default: true
                ),
                "afterMatch": .string(
                    description:
                        "For insert, or insert_url with card false: the whole paragraph (by its visible text) to put the link right after, instead of at the end. Refused if no paragraph or several match"
                ),
                "heading": .string(
                    description:
                        "For insert_section: the heading or subheading of the target to name, by its text (exact, else the one containing it). Omit with paragraphId for the target's first heading"
                ),
                "paragraphId": .string(
                    description: "For insert_section instead of heading: the target paragraph's UUID"
                ),
                "position": .string(
                    description:
                        "For insert_section: end (default) or below_title (right under the title, after any existing section-link chips)",
                    default: .string("end"),
                    enum: [.string("end"), .string("below_title")]
                ),
                "clearExistingSectionLinks": .boolean(
                    description: "For insert_section: first remove the note's existing section-link chips",
                    default: false
                ),
                "targetFolderIdentifier": .string(
                    description:
                        "For insert_section into another note: the folder that note must still be in, by its @id or x-coredata:// id"
                ),
                "target_folder_identifier": .string(
                    description: "The same folder as targetFolderIdentifier, under the spelling the Notes engine took."
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(
                    description:
                        "insert, insert_url, insert_section: preview the change without writing; the result carries revisionBefore",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this link change returned; the change is refused unless the note, its folder, its text, and its previewed arguments still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    static func storedTranscript(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_stored_transcript",
            title: "Read Stored Transcripts",
            description:
                "Read the transcript Apple Notes already stored for a note's voice recordings, one entry per recording with its transcript (null, with needsTranscription, when Notes has not made one yet). This does not run speech recognition. Pass attachmentIdentifier to read one recording only. This is iMCP+'s own answer to the Notes engine's notes_transcribe tool in its stored form, which it replaces. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "attachmentIdentifier": .string(
                    description: "The identifier of one audio attachment, as notes_attachments lists it"
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func drawings(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_list_drawings",
            title: "Read Note Drawings",
            description:
                "Read a note's drawings as vector strokes: every classic PencilKit drawing (com.apple.drawing) and Paper drawing (com.apple.paper) in body order, one entry per attachment with its identifier, kind, strokeCount, and strokes (each stroke's inkType, color as red/green/blue from 0 to 255 and alpha from 0 to 1, width, and points with x, y, width, opacity, and force). Each entry that carries strokes also has svg, and the result's svg joins those documents in body order with drawingCount. Pass attachmentIdentifier to read one drawing only. Classic drawings decode in full. Paper drawings decode through NotesShared's drawings helper, which carries strokes but not Paper shapes, so a Paper entry with strokes is marked vectorDecode strokes-only and one with none is marked raster-fallback with an error, its fallback image never returned as SVG. This is iMCP+'s own answer to the Notes engine's drawing and paper read commands, including their --svg forms, which it replaces. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "attachmentIdentifier": .string(
                    description:
                        "The identifier of one drawing or Paper attachment, as notes_structure lists it in objects"
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func syncNudge(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_sync_nudge",
            title: "Nudge Notes Sync",
            description:
                "Ask Notes to upload, now, the notes that wait to upload. It finds every note whose upload is pending (or only the notes named by ids), asks Notes itself to save each one by moving it into the folder it is already in — the same touch iMCP+ makes after its own writes, which changes no text — then polls until none of them is pending or timeout passes. This is iMCP+'s own answer to the Notes engine's sync-nudge command, which created and trashed a throwaway note to wake sync: that note uploaded only itself, so iMCP+ touches the pending notes themselves instead, verifies that none is left pending, and leaves nothing behind. wait (default 3, at most 60) is the pause after touching before the first check, the engine's --wait. timeout (default 120, at most 600) bounds the whole wait. verified is true only when nothing is left pending; a timed-out result lists the still-pending notes under pending. Refuses when Notes is not running (its next launch uploads everything) or when the pending notes cannot be read. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "ids": .array(
                    description:
                        "Only nudge these notes (ids as the other Notes tools return them, up to 200). Left out, every note that waits to upload is nudged",
                    items: .string()
                ),
                "timeout": .integer(
                    description: "How long, in seconds, to wait for the uploads to finish (1 to 600, default 120)",
                    default: .int(120),
                    minimum: 1,
                    maximum: 600
                ),
                "wait": .integer(
                    description:
                        "Seconds to wait after touching the notes before the first check (0 to 60, default 3)",
                    default: .int(3),
                    minimum: 0,
                    maximum: 60
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    static func syncPush(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_sync_push",
            title: "Relaunch Notes to Sync",
            description:
                "Quit and relaunch the Notes app so its launch-time sync picks up changes written outside Notes. This quits Notes.app gracefully, like quitting it by hand, and relaunches it hidden: Notes windows close and reopen, and unsaved editing state in Notes can be lost if Notes cannot save it on quit. Ask the person before using it. It refuses when Notes is not running, and it never forces Notes to quit. Afterwards it verifies that Notes quit, relaunched, and that the sync status can be read; uploadVerified is always false, because a relaunch starts the sweep without proving any upload finished — check the change on another device before calling it synced. verifyFolder (or verifyFolders for several, up to 200) names a folder already saved in the Notes database, by its @id from notes_folders, its exact name, or a path such as Parent/Child, optionally scoped by account: a folder that is not in the database, matches more than one folder, or is in another account is refused before Notes is quit. After the relaunch and the sync status readback, each folderVerification entry reports whether the running Notes app shows that folder by exact name in its account (adoptedByNotes, with parentVerified for its parent placement and a reason such as not_adopted or scripting_unavailable), which is the Notes engine's sync-push --verify-folder check; saved in the database and adopted by the app stay separate claims, and neither proves an upload. A folder the app has not adopted within timeout makes status verification_failed and verified false, with the reason in warnings. timeout (default 60, at most 600) bounds each wait: for Notes to quit, to relaunch, and for a verified folder to be adopted. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "timeout": .integer(
                    description:
                        "How long, in seconds, each wait may take: for Notes to quit, to relaunch, and for a verified folder to be adopted (1 to 600, default 60)",
                    default: .int(60),
                    minimum: 1,
                    maximum: 600
                ),
                "verifyFolder": .string(
                    description:
                        "One saved folder to verify after the relaunch, by its @id from notes_folders, its exact name, or a path such as Parent/Child. Pass verifyFolder or verifyFolders, not both"
                ),
                "verifyFolders": .array(
                    description:
                        "Saved folders to verify after the relaunch, each by its @id from notes_folders, its exact name, or a path such as Parent/Child (up to 200). Pass verifyFolder or verifyFolders, not both",
                    items: .string()
                ),
                "account": .string(
                    description:
                        "The account the folder named by verifyFolder or verifyFolders is in, such as iCloud. Only applies with a folder to verify; a folder in another account is refused before Notes is quit"
                ),
            ],
            required: [],
            destructive: true,
            defaults: defaults
        )
    }

    static func appendRich(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_append_rich",
            title: "Append to Note Without Rewriting It",
            description:
                "Append text to a note through Notes' own editor, so existing checklists, tags, tables, links, and attachments are kept (notes_append rewrites the whole body). Pass content (plaintext by default, or format markdown for Notes' native Markdown importer: headings, lists, checklists, bold and italic) or blocks, ordered compose blocks rendered to Markdown first (format is then forced to markdown; attachment blocks and a title block are refused). position end (default) adds after the existing body; position start adds below the title, above the existing body. Web and mail addresses in the new text become tappable links unless linkify is false. The write is refused unless expectedContentHash is the contentHash of the note's current text, or revisionBefore from a dryRun of this tool still matches: with dryRun nothing is written and the result carries that token, binding the note, its folder, and its text hash. With unguarded: true the write skips that check instead (the Notes engine's --unguarded, for its append and prepend commands); it can't be combined with dryRun, revisionBefore, or expectedContentHash. folderIdentifier additionally refuses unless the note is still in that folder, checked in the same call that changes it. preserveAttachments says the note's existing attachments must be kept: the append goes through Notes' own editor, which keeps every existing attachment object in place and verifies the old text and objects read back, but it does not freeze or digest the attachments' payloads as the Notes engine's attachment snapshot did, and incoming blocks are then text and inline hyperlinks only. Verified by reading back that the old text is intact and the new text is present. This is iMCP+'s own answer to the Notes engine's notes_preview_add_content and notes_add_content tools, which it replaces. Needs Allow tools that make changes; a dry run writes nothing and works while they are off.",
            properties: [
                "id": .string(description: idHelp),
                "note_id": .string(
                    description: "The same note id as id, under the spelling the Notes engine took."
                ),
                "note_uuid": .string(
                    description: "The same note id as id, under the spelling the Notes engine took."
                ),
                "content": .string(description: "The text to append. Pass content or blocks, not both"),
                "blocks": .array(
                    description:
                        "Ordered compose blocks instead of content: objects with a type (body, heading, subheading, quote, code, bulleted, dashed, numbered, checklist, divider, link, table) and text or runs, items, or rows as that type takes. Attachment blocks are refused, as are a title block",
                    items: .object(properties: [:], additionalProperties: true)
                ),
                "format": .string(
                    description: "plaintext (default) or markdown. With blocks, markdown is forced",
                    default: .string("plaintext"),
                    enum: [.string("plaintext"), .string("markdown")]
                ),
                "position": .string(
                    description:
                        "end (default) adds after the existing body; start adds below the title, above the existing body. The engine's append and prepend spellings also work",
                    default: .string("end"),
                    enum: [.string("end"), .string("start"), .string("append"), .string("prepend")]
                ),
                "linkify": .boolean(
                    description:
                        "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep them as plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description:
                        "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(
                    description:
                        "Preview the append without writing anything; the result carries revisionBefore for the real append",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this append returned; the append is refused unless the note, its folder, and its text still match it"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
                "preserveAttachments": .boolean(
                    description:
                        "Keep the note's existing attachments: they stay in place through Notes' own editor and read back afterwards, but their payloads are not snapshotted or digested. With blocks, only text and inline hyperlinks are accepted then",
                    default: false
                ),
                "preserve_attachments": .boolean(
                    description:
                        "The same switch as preserveAttachments, under the spelling the Notes engine took.",
                    default: false
                ),
                "unguarded": .boolean(
                    description:
                        "Write without the expectedContentHash/revisionBefore check, as the Notes engine's --unguarded did. Can't be combined with dryRun, revisionBefore, or expectedContentHash",
                    default: false
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    private static let anchorHelp: JSONSchema =
        .object(
            description:
                "A paragraph: {\"index\": n} (from 0, counted in the note as it is when this edit applies) or {\"containing\": \"text\"} (the one paragraph whose text contains it; refused if none or several do). Prefer containing, and take indexes from a dry run's paragraphs",
            properties: [
                "index": .integer(description: "Paragraph number from 0", minimum: 0),
                "containing": .string(description: "Text that exactly one paragraph contains"),
            ],
            additionalProperties: false
        )

    private static let matchHelp: JSONSchema =
        .object(
            description:
                "Text to find: find (must match once unless occurrence is given), in_paragraph, occurrence (from 1)",
            properties: [
                "find": .string(description: "The text to find"),
                "in_paragraph": anchorHelp,
                "occurrence": .integer(description: "Which match to take, from 1", minimum: 1),
            ],
            required: ["find"],
            additionalProperties: false
        )

    static func edit(
        defaults: UserDefaults,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> Tool {
        let edit: JSONSchema = .object(
            description: "One edit. Which other properties it takes depends on op, and any other is refused",
            properties: [
                "op": .string(
                    description:
                        "replace_text (find or range, with), delete_text (find or range), insert_text (text and one of before, after, start_of_paragraph, end_of_paragraph, offset), replace_paragraph (paragraph, with), delete_paragraph (paragraph, through), insert_paragraphs (paragraphs, position), set_checked (paragraph, checked), set_style (paragraph, style, clear_bold: changes a paragraph's style, in any paragraph, also one that holds an attachment), format_text (paragraph, optional find and occurrence, and bold, italic, underline, strikethrough as true or false, and link as an address or null: changes the formatting or link of the paragraph's text or of one match in it), set_cell (table or attachment, row, column, text), insert_rows (table or attachment, rows, at), delete_row (table or attachment, and row, or key and value), delete_attachment (attachment), move_attachment (attachment, paragraph, place), insert_attachment (path, or base64 with filename; optional paragraph and place), insert_drawing (svg, or drawing, with allow_svg_loss and svg_analysis_digest for svg), prune_table (orphan_attachment, visible_table). The last eight go alone, one per call",
                    enum: NotesEdit.opProperties.keys.sorted().map { .string($0) }
                ),
                "find": .string(description: "replace_text and delete_text: the text to find"),
                "in_paragraph": anchorHelp,
                "occurrence": .integer(
                    description: "replace_text and delete_text: which match to take, from 1",
                    minimum: 1
                ),
                "range": .array(
                    description:
                        "replace_text and delete_text, instead of find: [start, end] in the note's stored text in UTF-16 units; an attachment is one unit",
                    items: .integer(minimum: 0)
                ),
                "with": .string(description: "replace_text and replace_paragraph: the new text, on one line"),
                "text": .string(
                    description:
                        "insert_text: the text to insert, on one line. set_cell: the cell's new text (empty clears it)"
                ),
                "table": .integer(
                    description:
                        "set_cell, insert_rows: which table, by its number among the note's tables, from 0 in text order",
                    minimum: 0
                ),
                "rows": .array(
                    description:
                        "insert_rows: the new rows, each with one cell per column of the table; no tabs or line breaks",
                    items: .array(items: .string())
                ),
                "at": .integer(
                    description: "insert_rows: the row the new rows go before, from 0 (default: after the last row)",
                    minimum: 0
                ),
                "key": .string(
                    description:
                        "delete_row, instead of row: the exact first-cell text of the row to delete (the table must have two columns and be the note's only attachment)"
                ),
                "value": .string(
                    description:
                        "delete_row with key: the exact second-cell text of that row (may be empty; defaults to empty)"
                ),
                "attachment": .string(
                    description:
                        "set_cell and insert_rows (instead of table), delete_attachment, move_attachment: the attachment's identifier (objects[].identifier from notes_structure) or its x-coredata://…/ICAttachment/pN id from notes_list_attachments"
                ),
                "svg": .string(
                    description:
                        "insert_drawing, instead of drawing: SVG source text, at most 1 MiB. Never a file name. A dry run returns svgAnalysis with analysisDigest and requiredLosses; a file that needs losses is refused until it is called again with allow_svg_loss and svg_analysis_digest from the preview"
                ),
                "drawing": .object(
                    description:
                        "insert_drawing, instead of svg: a drawing object with strokes and/or shapes. A stroke is {inkType (one of com.apple.ink.pen, pencil, marker, monoline, fountainPen, watercolor, crayon, reed), color {red, green, blue (0 to 255), alpha (0 to 1)}, width, optional opacity, points [{x, y, optional width, optional opacity}]}; a width is a PencilKit size, and pen and monoline ink paint twice the size minus 4 points, so sizes too small to show are raised (to 2.5, or 4 for fountain pen) and widenedStrokes counts those strokes in the result. A shape is {shape (rectangle, roundedRectangle, ellipse, line, star, regularPolygon, chatBubble or arrowShape), frame [x, y, width, height], and optional rotation, fillColor, strokeColor, lineWidth, opacity, cornerRadius, sides, starPoints, innerRadius, startLineMarker/endLineMarker (none or arrow), lineStart/lineEnd}; shapes are saved as strokes",
                    properties: [:],
                    additionalProperties: true
                ),
                "allow_svg_loss": .array(
                    description:
                        "insert_drawing with svg: the visible losses to accept, each one the preview's requiredLosses named (geometry-approximation, paint-approximation, drop-content)",
                    items: .string(enum: NotesEdit.svgLosses.map { .string($0) }),
                    maxItems: 3
                ),
                "svg_analysis_digest": .string(
                    description:
                        "insert_drawing with svg: svgAnalysis.analysisDigest from the preview, exactly as it came. Required to apply an SVG drawing"
                ),
                "orphan_attachment": .string(
                    description:
                        "prune_table: the identifier (a UUID from notes_structure) of the table attachment that no longer appears in the note's body"
                ),
                "visible_table": .string(
                    description:
                        "prune_table: the identifier of the table attachment the body shows; the note must hold exactly these two tables"
                ),
                "orphanAttachment": .string(
                    description: "prune_table: the same table as orphan_attachment, under its camelCase spelling."
                ),
                "visibleTable": .string(
                    description: "prune_table: the same table as visible_table, under its camelCase spelling."
                ),
                "row": .integer(description: "set_cell: the cell's row, from 0", minimum: 0),
                "column": .integer(description: "set_cell: the cell's column, from 0", minimum: 0),
                "place": .string(
                    description:
                        "move_attachment and insert_attachment: put the attachment in its own paragraph before or after paragraph (default after)",
                    enum: ["before", "after"].map { .string($0) }
                ),
                "path": .string(
                    description:
                        "insert_attachment: the absolute path of a file inside the attachments folder (\(NotesAttachmentFolder.defaultURL.path))"
                ),
                "base64": .string(
                    description: "insert_attachment, instead of path: the file's contents, base64 encoded"
                ),
                "filename": .string(description: "insert_attachment with base64: the file's name, with its extension"),
                "before": matchHelp,
                "after": matchHelp,
                "start_of_paragraph": anchorHelp,
                "end_of_paragraph": anchorHelp,
                "offset": .integer(description: "insert_text: position in the stored text in UTF-16 units", minimum: 0),
                "paragraph": anchorHelp,
                "through": anchorHelp,
                "from": anchorHelp,
                "to": anchorHelp,
                "keep_attachments": .boolean(
                    description:
                        "delete_range: when the range holds attachments or tables, delete the other paragraphs and keep those, instead of refusing"
                ),
                "checked": .boolean(description: "set_checked: whether the checklist item is done"),
                "style": .string(
                    description:
                        "set_style: the paragraph's new style: \(NotesEdit.paragraphStyleNames.joined(separator: ", "))",
                    enum: NotesEdit.paragraphStyleNames.map { .string($0) }
                ),
                "clear_bold": .boolean(
                    description:
                        "set_style: also remove bold from the paragraph's text, as a heading that is also bold looks doubled"
                ),
                "bold": .boolean(description: "format_text: true to make the text bold, false to remove bold"),
                "italic": .boolean(description: "format_text: true to make the text italic, false to remove italic"),
                "underline": .boolean(description: "format_text: true to underline the text, false to remove it"),
                "strikethrough": .boolean(
                    description: "format_text: true to strike the text through, false to remove it"
                ),
                "link": .anyOf([
                    .string(
                        description:
                            "format_text: the address to link the text to (http, https or mailto only; for a link to another note use notes_link). Pass null to remove the links on the text"
                    ),
                    .null,
                ]),
                "highlight": .anyOf([
                    .string(
                        description:
                            "format_text: a highlight color (Purple, Pink, Orange, Mint or Blue) for the text. Pass null to remove highlighting"
                    ),
                    .null,
                ]),
                "paragraphs": .array(
                    description: "insert_paragraphs: 1 to \(NotesEdit.maxParagraphs) paragraphs to insert",
                    items: .object(
                        properties: [
                            "text": .string(
                                description:
                                    "The paragraph's text; a line feed starts another paragraph of the same style"
                            ),
                            "style": .string(
                                description:
                                    "body (default), heading, subheading, monospaced, bulleted, dashed, numbered, or checklist",
                                enum: NotesEdit.newParagraphStyleNames.map { .string($0) }
                            ),
                            "checked": .boolean(description: "For a checklist item, whether it is done"),
                        ],
                        required: ["text"],
                        additionalProperties: false
                    )
                ),
                "position": .object(
                    description:
                        "insert_paragraphs: where the paragraphs go: {\"end\": true}, {\"before\": paragraph}, or {\"after\": paragraph}",
                    properties: [
                        "end": .boolean(description: "true to insert at the end of the note"),
                        "before": anchorHelp,
                        "after": anchorHelp,
                    ],
                    additionalProperties: false
                ),
            ],
            required: ["op"],
            additionalProperties: false
        )
        return make(
            name: NotesEdit.toolName,
            title: "Edit Note In Place",
            description:
                "Change part of a note in place and keep everything else byte for byte: links, checklists, tables, drawings, scans, native tags, note-link chips, link cards, and attachments of every kind, in any paragraph (notes_update and notes_append send a note that has them here). Give 1 to \(NotesEdit.maxEdits) edits: replace_text, delete_text, insert_text, replace_paragraph, delete_paragraph, insert_paragraphs, set_checked, set_style, format_text and delete_range (paragraphs from to, inclusive; refused when the range holds an attachment or table unless keep_attachments is true, which deletes the rest and keeps those paragraphs). The text edits apply in order and all or nothing; index and occurrence count in the note as each edit leaves it, so prefer text anchors (find, containing). Text anchors must match exactly once, or the edit is refused. New text is one line (use insert_paragraphs for more) and takes the formatting of its neighbor; insert_paragraphs takes the styles body, heading, subheading, monospaced, bulleted, dashed, numbered and checklist. Web and mail addresses in text that an edit adds become tappable links unless linkify is false (the result's linksAdded says how many). set_style (paragraph, style: title, heading, subheading, body, monospaced, bulleted, dashed, numbered or checklist; optional clear_bold) and format_text (paragraph, optional find and occurrence to narrow it to one match, then bold, italic, underline and strikethrough, each true to set or false to clear, link: an http, https or mailto address to link the text to, or null to remove its links (other schemes are refused, and a link to another note is made with notes_link), and highlight: Purple, Pink, Orange, Mint or Blue, or null to remove highlighting) change style and formatting only, keep all text, and work in any paragraph, the first and last included, in paragraphs that hold an inline image, a link chip or a tag, and in empty paragraphs. They can be combined with text edits in one call: they are applied after the text edits, to the note they leave, so their paragraph indexes count the edited note (a dry run shows them). A new paragraph can have the title style only where it becomes paragraph 0 (position before paragraph 0). A table's paragraph takes neither text nor a style, and the note's empty last paragraph (the one after a final line feed) has no character to carry a style. An attachment (shown as U+FFFC in a paragraph's text) is never deleted, added or moved by a text edit: change the text beside it, and when replace_paragraph or replace_text covers one, keep a U+FFFC in the new text for each one it covers. A text edit that would delete, add or move an attachment, or put text in a table's paragraph, is refused with a message that says what to do instead. Tables and attachments change through eight edits of their own, each alone in its call and made with Notes' own code: set_cell (table: its number among the note's tables from 0, or attachment: its id; row, column from 0; text) changes one cell; insert_rows (table or attachment; rows, each with one cell per column; at, the row they go before from 0, or the end without it) adds rows; delete_row (table or attachment, and row from 0, or key and value: the exact two cells of the row, which needs a two-column table that is the note's only attachment) deletes one row; delete_attachment (attachment) takes it out of the text and deletes it as Notes deletes one that is no longer used (Notes removes its file when it quits); move_attachment (attachment, paragraph, place before or after) makes it its own paragraph there; insert_attachment (path inside the attachments folder, or base64 with filename; paragraph and place, or the end of the note) adds a file; insert_drawing (svg text, or a drawing object with strokes and/or shapes; exactly one of them, at the end of the note; for svg, a dry run returns svgAnalysis with analysisDigest and requiredLosses, a file that needs losses is refused until the call is repeated with allow_svg_loss and svg_analysis_digest, and applying an svg drawing needs that digest) adds a Paper drawing (Needs macOS 27 for a system Paper attachment; otherwise Notes' classic drawing attachment); prune_table (orphan_attachment, visible_table: the ids of the note's two tables, the orphan being one that no longer appears in the body) removes the hidden table, only while the digests its dry run returned still hold (bodyDigest, attachmentSnapshotDigest, visibleTableDigest, orphanTableDigest, and the revision inside revisionBefore). Attachment ids are objects[].identifier from notes_structure. These eight need Allow tools that make changes even for a dry run. A dry run describes the change (the table's cells, the attachment, where it lands). A write first saves the note's attachment details, the table's cells, and a deleted attachment's file to iMCP+'s backup folder (attachmentBackup, tableBackup, fileBackup), then reads the note back (verified) and its attachment rows again a few times, clearing a mark Notes puts on one it kept (attachmentsVerified, marksCleared); an error says if one is missing or still marked, and then Notes must not be quit. Notes makes a new attachment's preview when it shows the note. Pass expectedContentHash from notes_get, or use the two-step the Notes engine's notes_preview_edit and notes_apply_edit take: with dryRun: true the result carries revisionBefore (binding the note, its folder, and its text), and passing it back instead of the hash applies the edit only if all three still match; folderIdentifier (or folder_identifier) likewise refuses unless the note is still in that folder. The engine's operations shape is accepted instead of edits (see operations); forms it cannot do the same way are refused by name. Pass dryRun: true first to see the paragraphs as the edits would leave them (the diff, the paragraphs with their indexes, formats, and the result text when short); a dry run writes nothing and works while changes are off (a table or attachment edit's dry run still needs changes on, as above). A real edit is checked by reading the note back in a fresh context (verified; text, every attachment, and the style, formatting and links asked for), and returns the new contentHash. When the read-back fails, verifyDetail lists up to 5 differing paragraphs with the parts each side's comparison key is built from (style, indent, block quote, done, link ranges with URLs, attachment offsets with identifiers and types). The result's planner is \"native\" when iMCP+ planned the text edits on the paragraphs itself (needed beside inline attachments, for U+FFFC text, and for the extra new-paragraph styles). Results also carry replicasBefore (and replicasAfter after a write): how many sync identities (replica UUIDs) the note's merge state holds, or \"unknown\"; a count that keeps growing across edits is worth reporting. cloudSync is the note's upload state right after the save (notePending, attachmentsPending, everPushed, inICloudAccount, uploadPending), read only; poll notes_structure for it to see when the edit has uploaded. Nothing forces a sync, and \"unknown\" means it could not be read. If someone is typing in the note at that moment, iMCP+ can't see their unsaved keystrokes. Private Notes features must be on. Writing needs Allow tools that make changes.",
            properties: [
                "id": .string(description: idHelp),
                "note_uuid": .string(
                    description:
                        "The note's UUID, under the spelling the Notes engine's edit tools take; the same note as id"
                ),
                "note_id": .string(
                    description: "The note's id, under the spelling the Notes engine took; the same values id takes"
                ),
                "expectedContentHash": .string(
                    description:
                        "The contentHash that notes_get returned for the note. Required for a write unless revisionBefore is passed instead; a dry run may omit it and derives it. The call is refused if the note changed since"
                ),
                "folderIdentifier": .string(description: folderGuardHelp),
                "folder_identifier": .string(
                    description: "The same folder as folderIdentifier, under the spelling the Notes engine took."
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore a dryRun of this edit returned, passed unchanged; the edit is refused unless the note is unchanged since (same note, same folder, same text, and for a table edit the same table)"
                ),
                "revision_before": .string(
                    description: "The same token, under the spelling the Notes engine took."
                ),
                "dryRun": .boolean(description: "Plan and preview the edits without writing anything", default: false),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "linkify": .boolean(
                    description:
                        "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep them as plain text",
                    default: true
                ),
                "edits": .array(
                    description: "The edits, in order",
                    items: edit,
                    minItems: 1,
                    maxItems: NotesEdit.maxEdits
                ),
                "operations": .array(
                    description:
                        "The Notes engine's edit operations instead of edits (its notes_preview_edit / notes_apply_edit shape): objects with op (replace, the default, or insert_after), a selector ({kind: text, text, scope, match, occurrence}, {kind: attachment, identifier}, {kind: blank} or {kind: styled}), a replacement (exactly one of text, runs or blocks), and expectedCount. Plain replacements map onto edits; forms notes_edit cannot do the same way (trim_line_breaks_before, blank and styled selectors, expectedCount above 1, formatted runs, quote/divider/link/table/attachment blocks, an attachment replaced with blocks) are refused with the reason, never dropped. Pass edits or operations, not both",
                    items: .object(properties: [:], additionalProperties: true),
                    minItems: 1,
                    maxItems: 256
                ),
            ],
            required: [],
            defaults: defaults,
            editor: editor,
            attachmentGuard: attachmentGuard
        )
    }

    static func createMarkdown(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_create_markdown",
            title: "Create Note From Markdown",
            description:
                "Create a note from Markdown with Notes' own native importer: # becomes the note's title and headings, - [ ] becomes a real checklist, bold and italic are kept. Web and mail addresses in the text become tappable links unless linkify is false. title adds a first heading when the Markdown has none. Pass blocks instead of markdown to create from ordered blocks (title, body, headings, lists, checklist, quote, code, divider, link, table), rendered to Markdown first; attachment blocks are refused. The note goes in the given folder (Parent/Child, its @id, or its x-coredata:// id) or the account's default folder. Verified by reading the new note back. Needs Allow tools that make changes.",
            properties: [
                "markdown": .string(description: "The note's Markdown"),
                "blocks": .array(
                    description:
                        "Ordered compose blocks instead of markdown: objects with a type (title, body, heading, subheading, quote, code, bulleted, dashed, numbered, checklist, divider, link, table) and text or runs, items, or rows as that type takes. Pass markdown or blocks, not both",
                    items: .object(properties: [:], additionalProperties: true)
                ),
                "title": .string(
                    description: "Title, used as a first heading when the Markdown does not start with one"
                ),
                "folder": .string(
                    description:
                        "Folder, written as Parent/Child, its @id, or its x-coredata:// id. Leave out for the default folder"
                ),
                "account": .string(
                    description:
                        "Account name, to choose among folders with the same name or the account for the default folder"
                ),
                "linkify": .boolean(
                    description:
                        "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep them as plain text",
                    default: true
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    static func createSmartFolder(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_create_smart_folder",
            title: "Create Smart Folder",
            description:
                "Create a native smart folder in Notes: a folder that collects notes by a query and holds none of its own. queryJSON is the Notes smart-folder query, as an object or its JSON text, for example {\"entity\": \"note\", \"type\": {\"and\": [{\"tag\": \"Coding\"}]}}; a tag filter must name a tag that exists in the destination account, and a folder filter an ordinary folder there. The folder goes at the account root (account: its name or @id, or the default account when left out) or under parent (an ordinary folder, by name, Parent/Child path, or @id), never both. Repeating the same title, destination, and query returns the existing folder unchanged; a same-title folder with a different query is refused before anything changes. To change an existing smart folder's query, pass repairExisting with its current stored query (the query field from notes_smart_folders) as ifCurrentQueryJSON; it is refused if the query changed since. The result is verified by reading the folder back in a fresh context. Needs Private Notes features and Allow tools that make changes. This is iMCP+'s own answer to the Notes engine's notes_cli smart-folder create, which it replaces.",
            properties: [
                "title": .string(description: "The smart folder's title. Required (name also works)"),
                "name": .string(description: "The same title as title, under the other spelling"),
                "queryJSON": smartFolderQuerySchema,
                "query_json": .string(
                    description:
                        "The same query as queryJSON, as JSON text, under the spelling the Notes engine took"
                ),
                "account": .string(
                    description:
                        "Account name or @id for a folder at its root. Leave out with parent for the default account"
                ),
                "parent": .string(
                    description:
                        "Parent ordinary folder, by name, Parent/Child path, or @id. Not with account"
                ),
                "repairExisting": .boolean(
                    description:
                        "Replace an existing smart folder's query. Requires ifCurrentQueryJSON",
                    default: false
                ),
                "repair_existing": .boolean(
                    description:
                        "The same switch as repairExisting, under the spelling the Notes engine took.",
                    default: false
                ),
                "ifCurrentQueryJSON": smartFolderQuerySchema,
                "if_current_query_json": .string(
                    description:
                        "The same current query as ifCurrentQueryJSON, as JSON text, under the spelling the Notes engine took"
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    static func deleteSmartFolder(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_delete_smart_folder",
            title: "Delete Smart Folder",
            description:
                "Delete one empty native smart folder, in the guarded two steps the Notes engine's notes_cli smart-folder delete takes. Copy the guards from a fresh notes_smart_folders row: identifier is its @id, ifTitle its name, ifCurrentQueryJSON its query field, ifAccountIdentifier the @id from notes_accounts for the account that row names, and ifParentIdentifier its parentFolder @id, or ifRoot when it has no parentFolder. With dryRun nothing is deleted and the result carries revisionBefore; apply with the same guards plus ifRevision, and it is refused if anything changed since the dry run. Ordinary folders, and smart folders holding child folders or notes, are refused. The result is verified by reading the tombstoned folder back in a fresh context. Needs Private Notes features; a dry run writes nothing and works while changes are off, the delete needs Allow tools that make changes. This replaces the engine's notes_cli smart-folder delete.",
            properties: [
                "identifier": .string(
                    description:
                        "The smart folder's @id from notes_smart_folders (its identifier, or x-coredata:// id). Required (id also works)"
                ),
                "id": .string(description: "The same folder as identifier, under the other spelling"),
                "ifTitle": .string(
                    description: "Exact current title, as notes_smart_folders shows it. Required"
                ),
                "ifCurrentQueryJSON": smartFolderQuerySchema,
                "ifAccountIdentifier": .string(
                    description:
                        "Exact current account identifier: the @id from notes_accounts for the account notes_smart_folders names. Required"
                ),
                "ifParentIdentifier": .string(
                    description:
                        "Exact current parent folder identifier (parentFolder @id from notes_smart_folders). Required unless ifRoot"
                ),
                "ifRoot": .boolean(
                    description:
                        "Require the smart folder to be at the account root. Not with ifParentIdentifier",
                    default: false
                ),
                "dryRun": .boolean(
                    description: "Plan only: delete nothing and return revisionBefore for the real delete",
                    default: false
                ),
                "dry_run": .boolean(
                    description: "The same switch as dryRun, under the spelling the Notes engine took.",
                    default: false
                ),
                "ifRevision": .string(
                    description: "The revisionBefore a matching dryRun returned. Required to apply"
                ),
            ],
            required: [],
            destructive: true,
            defaults: defaults
        )
    }
}

/// MCP arguments as plain JSON values, which is what the pure layer validates.
enum NotesPrivateArguments {
    static func plain(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    /// A result as an MCP value.
    static func value(_ object: [String: Any]) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Value.self, from: data)
    }
}
