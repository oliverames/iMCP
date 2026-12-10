import CryptoKit
import Foundation
import JSONSchema
import MCP

/// Where an attachment identifier lives, found by scanning the Notes database:
/// the scripting ids of its note and of the attachment, and the attachment's file name.
struct NotesLocatedAttachment: Sendable {
    let noteScriptID: String
    let attachmentScriptID: String
    let fileName: String
}

/// Finds the note an attachment identifier belongs to, so a Downloads save can name the
/// attachment alone, as the Notes engine's `notes_save_to_downloads` took it.
typealias NotesAttachmentLocator = @Sendable (String) async throws -> NotesLocatedAttachment?

/// The tools that find, edit, organize, export, and attach files to notes through the Notes app.
///
/// A note is named by either of its two ids: the database UUID that the tools reading the database call `@id`
/// (and that these tools return as `identifier`), or the id that the Notes app gives it, such as
/// `x-coredata://…/ICNote/p12` (returned as `scriptIdentifier`). A UUID is turned into the Notes app's id
/// before the script runs, through `NotesIDMapping`.
enum NotesOrganizeTools {
    /// The tools that change something, and so are offered only while the person allows changes.
    static let writeToolNames: Set<String> = [
        "notes_update", "notes_append", "notes_delete", "notes_move", "notes_rename_folder",
        "notes_delete_folder", "notes_batch_delete", "notes_batch_move", "notes_add_attachment",
        "notes_save_attachment", "notes_export_to_downloads", "notes_save_saved_search",
        "notes_delete_saved_search", "notes_save_template", "notes_delete_template",
    ]

    /// The subset of `writeToolNames` that support `dryRun: true` previews and remain offered
    /// as read-only preview tools while "Allow tools that make changes" is off, matching
    /// `NotesPrivateTools`.
    static let dryRunWriteToolNames: Set<String> = [
        "notes_delete", "notes_move", "notes_batch_delete", "notes_batch_move", "notes_add_attachment",
    ]

    /// The tools that only look, which need the person's permission to use the Notes app and nothing else.
    static let readToolNames: Set<String> = [
        "notes_get", "notes_list_recent", "notes_selected", "notes_folder_tree", "notes_default_location",
        "notes_list_attachments", "notes_markdown", "notes_export", "notes_list_saved_searches",
        "notes_list_templates", "notes_template", "notes_validate_template",
    ]

    /// The tools that bring Notes to the front with something open. They change nothing in Notes,
    /// but they change what is on screen, so they aren't offered as tools that only read.
    static let showToolNames: Set<String> = [
        "notes_show", "notes_show_folder", "notes_show_account", "notes_show_attachment",
    ]

    private static let accountValue: JSONSchema =
        .string(
            description:
                "The name of the account that holds the folder, such as iCloud. Leave it out for the default account"
        )
    private static let idValue: JSONSchema =
        .string(
            description:
                "The note's id: either its UUID (the identifier or @id that any Notes tool returns) or the Notes app's id such as x-coredata://…/ICNote/p12 (scriptIdentifier)"
        )
    private static let folderIDValue: JSONSchema =
        .integer(
            description:
                "A folder to export, by its numeric folder id (the Z_PK the Notes engine's export took as folderId), in place of ids or folder",
            minimum: 0
        )
    private static let changesNotice =
        "Allowed only while iMCP+'s Notes settings allow changes."
    private static let lossNotice =
        "Setting a note's text through Notes' scripting interface drops what that interface can't carry: checklist state, native tags, tables, link previews, and attachments. So a note that has any of those, links, or inline objects, or is shared, goes through Notes' own editor instead (notes_edit's native path) while Private Notes features are on, and is refused while they are off. That path keeps everything it doesn't replace and refuses a change to a table or an attachment. A note with a password is refused."

    static func tools(
        isEnabled: @escaping @Sendable () -> Bool,
        runner: any NotesScriptRunning,
        attachmentFolder: URL = NotesAttachmentFolder.defaultURL,
        downloadsGrant: NotesDownloadsGrant = NotesDownloadsGrant(),
        attachmentLocator: NotesAttachmentLocator? = nil,
        savedSearchFile: URL = NotesSavedSearchStore.defaultFile,
        templateDirectory: URL = NotesTemplateStore.defaultDirectory,
        mapper: any NotesIDMapping,
        traitLookup: @escaping NotesTraitLookup,
        linkCardLookup: @escaping NotesLinkCardLookup = { _ in [] },
        exportAssetLookup: NotesExportAssetLookup? = nil,
        templateRecordLookup: NotesTemplateRecordLookup? = nil,
        attachmentGuard: NotesAttachmentGuard = .unreadable,
        recovery: any NotesRecovering = NotesRecoveryUnavailable(),
        rich: NotesRichRewrite? = nil,
        folderEngine: NotesFolderEngine = .unavailable,
        folderTree: any NotesFolderTreeReading = NoNotesFolderTree()
    ) -> [Tool] {
        let savedSearches = NotesSavedSearchStore(file: savedSearchFile)
        let templates = NotesTemplateStore(directory: templateDirectory)
        return readTools(
            runner: runner,
            mapper: mapper,
            linkCardLookup: linkCardLookup,
            savedSearches: savedSearches,
            templates: templates,
            templateRecordLookup: templateRecordLookup
        )
            + writeTools(
                isEnabled: isEnabled,
                runner: runner,
                attachmentFolder: attachmentFolder,
                downloadsGrant: downloadsGrant,
                attachmentLocator: attachmentLocator,
                savedSearches: savedSearches,
                templates: templates,
                mapper: mapper,
                traitLookup: traitLookup,
                exportAssetLookup: exportAssetLookup,
                templateRecordLookup: templateRecordLookup,
                attachmentGuard: attachmentGuard,
                recovery: recovery,
                rich: rich,
                folderEngine: folderEngine,
                folderTree: folderTree
            )
    }

    // MARK: - Reading

    static func readTools(
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping,
        linkCardLookup: @escaping NotesLinkCardLookup = { _ in [] },
        savedSearches: NotesSavedSearchStore = NotesSavedSearchStore(),
        templates: NotesTemplateStore = NotesTemplateStore(),
        templateRecordLookup: NotesTemplateRecordLookup? = nil
    ) -> [Tool] {
        [
            Tool(
                name: "notes_get",
                description:
                    "Read one note through the Notes app by its id (UUID or x-coredata:// id): title, folder, account, dates, plain text, and a contentHash of the text. Pass the contentHash back as expectedContentHash to the tools that change or delete a note, so that a write is refused if the note changed. Set includeHTML for the note's HTML. A note locked with a password has no text and no contentHash.",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "includeHTML": .boolean(description: "Also return the note's HTML body", default: false),
                    ],
                    required: ["id"],
                    additionalProperties: false
                ),
                annotations: .init(title: "Get Note", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let note = try await fetchNote(resolved.scriptID, runner: runner)
                var object = noteValue(note, uuids: await mapper.uuids(forResultIDs: [note.id, note.folderID]))
                if try bool("includeHTML", in: arguments) ?? false {
                    object["html"] = .string(note.bodyHTML)
                }
                if !note.isPasswordProtected {
                    NoteCard.show(title: note.title, html: note.bodyHTML, folder: note.folder, account: note.account)
                }
                return Value.object(object)
            },

            Tool(
                name: "notes_list_recent",
                description:
                    "List the notes that changed most recently, newest first, with identifier (UUID), scriptIdentifier, title, folder, and modified date. Notes in Recently Deleted are left out. Scan one folder, or the whole account.",
                inputSchema: .object(
                    properties: [
                        "limit": .integer(
                            description: "Maximum notes to return",
                            default: .int(20),
                            minimum: 1,
                            maximum: NotesOrganizeInput.maximumListed
                        ),
                        "folder": .string(
                            description: "A folder to list, written as Parent/Child. Leave it out for the whole account"
                        ),
                        "account": accountValue,
                    ],
                    additionalProperties: false
                ),
                annotations: .init(title: "List Recent Notes", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let limit = try NotesOrganizeInput.validatedLimit(try int("limit", in: arguments), default: 20)
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let path = try await NotesFolderResolver.resolvedPath(
                    try string("folder", in: arguments).map(NotesFolderPath.parse) ?? NotesFolderPath(components: []),
                    account: account,
                    runner: runner
                )
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.listNotes(account: account, folder: path)
                )
                let recent = NotesScriptSummary.recent(try NotesScriptSummary.list(from: fields), limit: limit)
                let uuids = await mapper.uuids(forResultIDs: recent.flatMap { [$0.id, $0.folderID] })
                return summaries(recent, name: "Recent Notes", uuids: uuids)
            },

            Tool(
                name: "notes_selected",
                description:
                    "List the notes that are selected in the Notes window, with identifier (UUID), scriptIdentifier, title, folder, and modified date.",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(title: "Get Selected Notes", readOnlyHint: true, openWorldHint: false)
            ) { _ in
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.selectedNotes
                )
                let selected = try NotesScriptSummary.list(from: fields)
                let uuids = await mapper.uuids(forResultIDs: selected.flatMap { [$0.id, $0.folderID] })
                return summaries(selected, name: "Selected Notes", uuids: uuids)
            },

            Tool(
                name: "notes_folder_tree",
                description:
                    "List an account's folders as a tree, with each folder's identifier (UUID), scriptIdentifier, and how many notes it holds.",
                inputSchema: .object(properties: ["account": accountValue], additionalProperties: false),
                annotations: .init(title: "Get Note Folder Tree", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.listFolders(account: account)
                )
                let folders = try NotesScriptFolder.list(from: fields)
                let uuids = await mapper.uuids(forResultIDs: folders.map(\.id))
                let tree = NotesScriptFolder.tree(folders)
                func value(_ node: NotesScriptFolder.Node) -> Value {
                    var object = NotesIdentifiers.fields(node.folder.id, uuids: uuids)
                    object["name"] = .string(node.folder.name)
                    object["account"] = .string(node.folder.account)
                    object["noteCount"] = .int(node.folder.noteCount)
                    object["folders"] = .array(node.children.map(value))
                    return Value.object(object)
                }
                return [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "name": "Note Folders",
                    "itemListElement": .array(tree.map(value)),
                ] as Value
            },

            Tool(
                name: "notes_default_location",
                description: "Say which account and folder the Notes app puts a new note in.",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(title: "Get Default Note Location", readOnlyHint: true, openWorldHint: false)
            ) { _ in
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.defaultLocation
                )
                guard fields.count == 4 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var folder = NotesIdentifiers.fields(
                    fields[2],
                    uuids: await mapper.uuids(forResultIDs: [fields[2]])
                )
                folder["name"] = .string(fields[3])
                return [
                    "account": ["identifier": .string(fields[0]), "name": .string(fields[1])],
                    "folder": .object(folder),
                ] as Value
            },

            Tool(
                name: "notes_show",
                description: "Open a note in the Notes window and bring Notes to the front.",
                inputSchema: .object(properties: ["id": idValue], required: ["id"], additionalProperties: false),
                annotations: .init(
                    title: "Show Note",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.showNote(resolved.scriptID)
                )
                var object: [String: Value] = [
                    "shown": .string(fields.first ?? ""), "name": .string(fields.dropFirst().first ?? ""),
                ]
                object.merge(await identifiers(fields.first ?? "", known: resolved, mapper: mapper)) { $1 }
                return Value.object(object)
            },

            Tool(
                name: "notes_show_folder",
                description: "Open a folder in the Notes window and bring Notes to the front.",
                inputSchema: .object(
                    properties: [
                        "folder": .string(
                            description:
                                "The folder, written as Parent/Child, or its UUID or x-coredata:// id from notes_folders"
                        ),
                        "account": accountValue,
                    ],
                    required: ["folder"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Show Note Folder",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let folderText = try requiredString("folder", in: arguments)
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let path: NotesFolderPath
                if let target = try? NotesOrganizeInput.moveTarget(folderText),
                    case .folder(let reference) = target
                {
                    path = NotesFolderPath(
                        components: try await NotesFolderResolver.components(
                            forReference: reference,
                            account: account,
                            runner: runner,
                            mapper: mapper
                        )
                    )
                } else {
                    path = try await NotesFolderResolver.resolvedPath(
                        try NotesOrganizeInput.requiredFolderPath(folderText),
                        account: account,
                        runner: runner
                    )
                }
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.showFolder(account: account, folder: path)
                )
                var object: [String: Value] = [
                    "shown": .string(fields.first ?? ""), "name": .string(fields.dropFirst().first ?? ""),
                ]
                object.merge(await identifiers(fields.first ?? "", mapper: mapper)) { $1 }
                return Value.object(object)
            },

            Tool(
                name: "notes_show_account",
                description: "Show an account in the Notes window and bring Notes to the front.",
                inputSchema: .object(
                    properties: [
                        "account": .string(
                            description:
                                "The account's name, such as iCloud, as notes_accounts lists it. Leave it out for the default account"
                        )
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Show Note Account",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.showAccount(account)
                )
                return [
                    "shown": .string(fields.first ?? ""), "name": .string(fields.dropFirst().first ?? ""),
                ] as Value
            },

            Tool(
                name: "notes_show_attachment",
                description:
                    "Show one of a note's attachments in the Notes window and bring Notes to the front. List the attachment ids with notes_list_attachments.",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "attachmentId": .string(
                            description:
                                "The attachment's id: the x-coredata:// id from notes_list_attachments, or the UUID that notes_attachments reports as @id"
                        ),
                    ],
                    required: ["id", "attachmentId"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Show Note Attachment",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let attachment = try await requiredAttachment(in: arguments, mapper: mapper)
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.showAttachment(id: resolved.scriptID, attachmentID: attachment)
                )
                return [
                    "shown": .string(fields.first ?? ""), "name": .string(fields.dropFirst().first ?? ""),
                    "note": .object(await identifiers(resolved.scriptID, known: resolved, mapper: mapper)),
                ] as Value
            },

            Tool(
                name: "notes_list_attachments",
                description:
                    "List a note's attachments through the Notes app, with id, name, content identifier, and URL.",
                inputSchema: .object(properties: ["id": idValue], required: ["id"], additionalProperties: false),
                annotations: .init(title: "List Note Attachments", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.listAttachments(resolved.scriptID)
                )
                let attachments = try NotesScriptAttachment.list(from: fields)
                // Notes' scripting leaves out a card's address when the app hasn't loaded it, so the
                // database's own record of each card supplies the url, title and summary.
                let cards = (try? await linkCardLookup(resolved.scriptID)) ?? []
                let cardScriptIDs = (try? await mapper.scriptIDs(forUUIDs: cards.map(\.id), kind: .attachment)) ?? [:]
                var cardByScriptID: [String: NoteLinkCard] = [:]
                for card in cards { cardScriptIDs[card.id.uppercased()].map { cardByScriptID[$0] = card } }
                return [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "numberOfItems": .int(attachments.count),
                    "itemListElement": .array(
                        attachments.map {
                            let card = cardByScriptID[$0.id]
                            var object: [String: Value] = [
                                "identifier": .string($0.id),
                                "name": .string($0.name.isEmpty ? (card?.title ?? "") : $0.name),
                            ]
                            if !$0.contentID.isEmpty { object["contentIdentifier"] = .string($0.contentID) }
                            if !$0.url.isEmpty {
                                object["url"] = .string($0.url)
                            } else if let card {
                                object["url"] = .string(card.url)
                            }
                            if let summary = card?.summary { object["description"] = .string(summary) }
                            if let created = NotesDates.iso($0.created) { object["dateCreated"] = .string(created) }
                            return Value.object(object)
                        }
                    ),
                ] as Value
            },

            Tool(
                name: "notes_markdown",
                description:
                    "Read one note as Markdown, converted from the HTML that the Notes app reports: headings, bold, italic, links, lists, and tables. Checklist state, native tags, and drawings aren't in that HTML; notes_read has them.",
                inputSchema: .object(properties: ["id": idValue], required: ["id"], additionalProperties: false),
                annotations: .init(title: "Get Note as Markdown", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let note = try await fetchNote(resolved.scriptID, runner: runner)
                var object = noteValue(note, uuids: await mapper.uuids(forResultIDs: [note.id, note.folderID]))
                object["encodingFormat"] = "text/markdown"
                let cards = (try? await linkCardLookup(resolved.scriptID)) ?? []
                object["text"] = .string(
                    NotesLinkCardMarkdown.appending(cards, to: NotesExporter.markdown(NotesExportItem(note)))
                )
                return Value.object(object)
            },

            Tool(
                name: "notes_export",
                description:
                    "Export notes as JSON, Markdown, or HTML, returned as text. Name the notes by id (UUID, x-coredata:// id, or the numeric id the Notes engine's export took), or give a folder or folderId to export its notes, newest first. Markdown notes start with front matter; JSON keeps each note's HTML and plain text. With template (a saved template's name, or standard-markdown), the export renders Markdown with that template, as the Notes engine's export --template did, and format must be markdown or omitted: the result carries the template name and any rendering warnings. A templated body is built from each note's database record — its blocks, runs, tags, and attachment placement — with tables decoded to rows and drawings decoded to SVG assets; a table or drawing that can't be decoded is omitted with a table_decode_failed or drawing_decode_failed warning, and an attachment with no readable file is omitted with a missing_asset warning naming it. A note whose record can't be read falls back to its scripting Markdown body. Without a template, notes are read through scripting as before.",
                inputSchema: .object(
                    properties: [
                        "format": .string(
                            description: "The export format",
                            enum: NotesExportFormat.allCases.map { .string($0.rawValue) }
                        ),
                        "template": .string(
                            description:
                                "A saved Markdown export template's name, or standard-markdown, to render the export with; implies Markdown",
                            minLength: 1,
                            maxLength: 64
                        ),
                        "ids": .array(
                            description:
                                "Notes to export, by UUID, x-coredata:// id, or numeric id, at most \(NotesOrganizeInput.maximumBatch)",
                            items: .string()
                        ),
                        "identifiers": .array(
                            description:
                                "The same notes as ids, under the spelling the Notes engine's export_notes took (UUID or numeric id)",
                            items: .string()
                        ),
                        "folder": .string(description: "A folder to export, written as Parent/Child, in place of ids"),
                        "folderId": folderIDValue,
                        "account": accountValue,
                        "limit": .integer(
                            description: "The most notes to export from a folder",
                            default: .int(25),
                            minimum: 1,
                            maximum: NotesOrganizeInput.maximumBatch
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(title: "Export Notes", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                // A template is loaded and validated before any note is
                // read, as the engine prepares its export template first.
                let exportTemplate = try exportTemplate(
                    in: arguments,
                    templates: templates
                )
                let format =
                    exportTemplate.template != nil ? NotesExportFormat.markdown : try exportFormat(in: arguments)
                let selection = try await exportItems(
                    from: arguments,
                    runner: runner,
                    mapper: mapper,
                    maximum: NotesOrganizeInput.maximumBatch,
                    folderLimitDefault: 25
                )
                if let template = exportTemplate.template {
                    let resolved = await templateRecords(
                        for: selection.items,
                        lookup: templateRecordLookup,
                        fallbackAssets: { _ in [] }
                    )
                    let rendered = try NotesTemplateExporter.render(
                        template: template,
                        records: resolved.records
                    )
                    var warnings = rendered.warnings
                    if templateHasFileAttachmentRules(template) {
                        warnings += missingTemplateAssetWarnings(resolved.fallbackMissingItems)
                    }
                    var result: [String: Value] = [
                        "format": .string(format.rawValue),
                        "numberOfItems": .int(selection.items.count),
                        "text": .string(rendered.markdown),
                        "template": .string(exportTemplate.name ?? rendered.templateName),
                    ]
                    if !warnings.isEmpty { result["warnings"] = templateWarningsValue(warnings) }
                    if !rendered.assets.isEmpty {
                        result["assets"] = .array(rendered.assets.map(Value.string))
                    }
                    return Value.object(result)
                }
                return [
                    "format": .string(format.rawValue),
                    "numberOfItems": .int(selection.items.count),
                    "text": .string(try NotesExporter.export(selection.items, as: format)),
                ] as Value
            },

            Tool(
                name: "notes_list_saved_searches",
                description:
                    "List the saved searches: named Boolean queries, in the Notes query syntax notes_fetch's structuredQuery takes. Save one with notes_save_saved_search and use its query with notes_fetch.",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(title: "List Saved Searches", readOnlyHint: true, openWorldHint: false)
            ) { _ in
                savedSearchesValue(savedSearches.items())
            },

            Tool(
                name: "notes_list_templates",
                description:
                    "List the saved Markdown export templates: named validated templates kept by iMCP+, in its Application Support folder. The built-in standard-markdown template is always available and is not listed. Read one with notes_template and save one with notes_save_template.",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(title: "List Templates", readOnlyHint: true, openWorldHint: false)
            ) { _ in
                templatesValue(templates)
            },

            Tool(
                name: "notes_template",
                description:
                    "Read one Markdown export template as JSON: a saved template as stored, or the built-in standard-markdown fully expanded. Validates it on the way, so a stored template that no longer validates is refused rather than returned.",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description: "The saved template's name, or standard-markdown for the built-in",
                            minLength: 1,
                            maxLength: 64
                        )
                    ],
                    required: ["name"],
                    additionalProperties: false
                ),
                annotations: .init(title: "Get Template", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                templateValue(try templates.load(try requiredString("name", in: arguments)))
            },

            Tool(
                name: "notes_validate_template",
                description:
                    "Validate a Markdown export template without saving it: pass either a saved template's name (or standard-markdown) or the template itself as an object. The result carries the normalized template — the standard template with the overrides filled in — and its schema version. A template is data only: rules name the Markdown each block becomes, with {{placeholder}} tokens from a fixed set, and an unknown placeholder, rule, or mode is refused with the paths that failed.",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description:
                                "A saved template's name, or standard-markdown; give this or template, not both",
                            minLength: 1,
                            maxLength: 64
                        ),
                        "template": .object(
                            description:
                                "The template to validate, as an object (schemaVersion 1, optional rule overrides extending standard-markdown), instead of a saved name",
                            properties: [:],
                            additionalProperties: true
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(title: "Validate Template", readOnlyHint: true, openWorldHint: false)
            ) { arguments in
                let name = try string("name", in: arguments)
                let given = arguments["template"]
                guard (name == nil) != (given == nil) else {
                    throw NotesWriteError.invalid("pass a saved template name or a template object, not both")
                }
                let raw: Any
                if let name {
                    raw = try templates.load(name)
                } else if let given {
                    raw = templatePlain(given)
                } else {
                    raw = NSNull()
                }
                let normalized = try NotesTemplates.validated(raw)
                return Value.object([
                    "status": .string("ok"),
                    "valid": .bool(true),
                    "schemaVersion": .int(NotesTemplates.schemaVersion),
                    "warnings": .array([]),
                    "template": templateValue(normalized),
                ])
            },
        ]
    }

    /// The export template an export tool's arguments name, loaded and
    /// validated, with its name. A template with a non-Markdown format is
    /// refused as the engine refuses it; a missing or invalid one throws the
    /// store's refusal before any note is read.
    private static func exportTemplate(
        in arguments: [String: Value],
        templates: NotesTemplateStore
    ) throws -> (name: String?, template: [String: Any]?) {
        guard let name = try string("template", in: arguments) else { return (nil, nil) }
        if let format = try string("format", in: arguments), format != NotesExportFormat.markdown.rawValue {
            throw NotesWriteError.invalid("export templates can only be used with Markdown")
        }
        var normalized = try NotesTemplates.validated(try templates.load(name))
        // The name the caller gave is the export's template identity, as the
        // engine sets its loaded template's name to the --template slug.
        normalized["name"] = name
        return (name, normalized)
    }

    /// Whether a normalized template would write any attachment file: its
    /// assets mode is not `omit` and at least one file-backed attachment rule
    /// is not omitted.
    private static func templateHasFileAttachmentRules(_ template: [String: Any]) -> Bool {
        let assets = template["assets"] as? [String: Any] ?? [:]
        guard (assets["mode"] as? String) != "omit" else { return false }
        let rules = template["rules"] as? [String: Any] ?? [:]
        let fileRules = [
            "attachment.image", "attachment.drawing.classic", "attachment.drawing.paper",
            "attachment.audio", "attachment.video", "attachment.pdf", "attachment.scan",
            "attachment.other",
        ]
        return fileRules.contains { ruleID in
            ((rules[ruleID] as? [String: Any])?["mode"] as? String) != "omit"
        }
    }

    /// The records a templated export renders, item by item: the database
    /// record `lookup` builds for a note when it has one, and otherwise the
    /// scripting body fallback (with whatever attachment files
    /// `fallbackAssets` fetched for that note, as an HTML or Downloads
    /// templated export fetched them before records existed). A locked note
    /// always takes the fallback, whose body is empty. `fallbackMissingItems`
    /// is the fallback items that still owe a per-note `missing_asset`
    /// warning: a recorded note's attachments warn per attachment in the
    /// renderer instead, so it never owes both.
    private static func templateRecords(
        for items: [NotesExportItem],
        lookup: NotesTemplateRecordLookup?,
        fallbackAssets: @Sendable (String) async -> [NotesExportAsset]
    ) async -> (records: [[String: Any]], fallbackMissingItems: [NotesExportItem]) {
        var records: [[String: Any]] = []
        var fallbackMissingItems: [NotesExportItem] = []
        for item in items {
            if !item.isPasswordProtected, let lookup,
                let record = try? await lookup(item.id)
            {
                records.append(record)
                continue
            }
            let assets =
                !item.isPasswordProtected && item.attachmentCount > 0
                ? await fallbackAssets(item.id) : []
            let fallback = NotesTemplateExporter.records(
                from: [item],
                assetsByNoteID: assets.isEmpty ? [:] : [item.id: assets]
            )
            records.append(fallback.first ?? [:])
            if !item.isPasswordProtected, item.attachmentCount > 0, assets.isEmpty {
                fallbackMissingItems.append(item)
            }
        }
        return (records, fallbackMissingItems)
    }

    /// The warnings a templated export owes for notes whose attachments it
    /// could not supply: one per note, in the engine's `missing_asset` shape.
    private static func missingTemplateAssetWarnings(
        _ items: [NotesExportItem]
    ) -> [NotesTemplateWarning] {
        items
            .filter { !$0.isPasswordProtected && $0.attachmentCount > 0 }
            .map { item in
                NotesTemplateWarning(
                    code: "missing_asset",
                    message: "Attachment has no readable asset file",
                    noteId: item.uuid ?? item.id
                )
            }
    }

    /// Templated-export warnings as an MCP value, in the engine's warning
    /// shape (a numeric note id when the note's id is numeric).
    private static func templateWarningsValue(_ warnings: [NotesTemplateWarning]) -> Value {
        .array(
            warnings.map { warning in
                var object: [String: Value] = [
                    "code": .string(warning.code),
                    "message": .string(warning.message),
                ]
                if let noteId = warning.noteId {
                    object["noteId"] = Int(noteId).map(Value.int) ?? .string(noteId)
                }
                if let identifier = warning.attachmentIdentifier {
                    object["attachmentIdentifier"] = .string(identifier)
                }
                return Value.object(object)
            }
        )
    }

    /// The export format an export tool's arguments name, or the refusal for any other.
    private static func exportFormat(in arguments: [String: Value]) throws -> NotesExportFormat {
        guard let name = try string("format", in: arguments), let format = NotesExportFormat(rawValue: name)
        else {
            let choices = NotesExportFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw NotesWriteError.invalid("format must be one of: \(choices)")
        }
        return format
    }

    /// The numeric folder id an export names (`folderId`, or the engine's `folder_id`):
    /// an integer, or a string of digits. Nil when neither argument is given.
    private static func exportFolderID(in arguments: [String: Value]) throws -> Int64? {
        for name in ["folderId", "folder_id"] {
            guard let value = arguments[name], !value.isNull else { continue }
            if let number = value.intValue {
                guard number >= 0 else { throw NotesWriteError.invalid("folderId must be a non-negative integer") }
                return Int64(number)
            }
            if let text = value.stringValue, let key = NotesReference.primaryKeyID(text) {
                return key
            }
            throw NotesWriteError.invalid("folderId must be a non-negative integer")
        }
        return nil
    }

    /// One exported note as a caller names it for an export: by UUID, by scripting id, or by
    /// the numeric database key the Notes engine's export identifiers took ("12"). Any other
    /// text is refused as it is for every other note reference.
    private static func exportReference(_ text: String) throws -> NotesReference {
        if let key = NotesReference.primaryKeyID(text) { return .primaryKey(key) }
        return try NotesReference.parse(text, label: "id", kind: .note)
    }

    /// The notes an export takes, and the title a written export file is named by: the one
    /// note's title, "Notes Export" for several notes, or the folder's name for a folder.
    ///
    /// Notes are named by ids (or identifiers), at most `maximum`, by a folder, or by a folder's
    /// numeric id (`folderId`, the integer the Notes engine's export took), whose newest
    /// `folderLimitDefault` notes the limit argument can lower.
    private static func exportItems(
        from arguments: [String: Value],
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping,
        maximum: Int,
        folderLimitDefault: Int
    ) async throws -> (items: [NotesExportItem], baseTitle: String) {
        let givenIDs = try strings("ids", in: arguments)
        let givenIdentifiers = try strings("identifiers", in: arguments)
        let folderID = try exportFolderID(in: arguments)
        let folderText = try string("folder", in: arguments)
        let ids: [String]
        let folderTitle: String?
        if givenIDs != nil, givenIdentifiers != nil {
            throw NotesWriteError.invalid("give ids or identifiers, not both")
        } else if folderID != nil, givenIDs != nil || givenIdentifiers != nil {
            throw NotesWriteError.invalid("export needs identifiers or folderId, not both")
        } else if folderID != nil, folderText != nil {
            throw NotesWriteError.invalid("give folder or folderId, not both")
        } else if let given = givenIDs ?? givenIdentifiers {
            guard !given.isEmpty else { throw NotesWriteError.invalid("ids can't be empty") }
            guard given.count <= maximum else {
                throw NotesWriteError.invalid("ids can have at most \(maximum) notes")
            }
            let references = try given.map(exportReference)
            var resolved: [String] = []
            for result in await mapper.resolve(references, kind: .note) {
                resolved.append(try result.get().scriptID)
            }
            ids = resolved
            folderTitle = nil
        } else if let folderID {
            let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
            let components = try await NotesFolderResolver.components(
                forReference: .primaryKey(folderID),
                account: account,
                runner: runner,
                mapper: mapper
            )
            let path = NotesFolderPath(components: components)
            let limit = min(try int("limit", in: arguments) ?? folderLimitDefault, maximum)
            let fields = try await runner.run(
                NotesOrganizeScripts.source,
                calling: NotesOrganizeScripts.listNotes(account: account, folder: path)
            )
            ids = NotesScriptSummary.recent(try NotesScriptSummary.list(from: fields), limit: limit).map(\.id)
            folderTitle = components.last
        } else if let folder = folderText {
            let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
            let path = try await NotesFolderResolver.resolvedPath(
                try NotesOrganizeInput.requiredFolderPath(folder),
                account: account,
                runner: runner
            )
            let limit = min(try int("limit", in: arguments) ?? folderLimitDefault, maximum)
            let fields = try await runner.run(
                NotesOrganizeScripts.source,
                calling: NotesOrganizeScripts.listNotes(account: account, folder: path)
            )
            ids = NotesScriptSummary.recent(try NotesScriptSummary.list(from: fields), limit: limit).map(\.id)
            folderTitle = path.components.last ?? folder
        } else {
            throw NotesWriteError.invalid("give ids, a folder, or folderId")
        }
        var notes: [NotesScriptNote] = []
        for id in ids { notes.append(try await fetchNote(id, runner: runner)) }
        let uuids = await mapper.uuids(forResultIDs: notes.map(\.id))
        let items = notes.map { NotesExportItem($0, uuid: uuids[$0.id]) }
        let baseTitle: String
        if let folderTitle {
            baseTitle = folderTitle
        } else {
            baseTitle = items.count == 1 ? items[0].title : "Notes Export"
        }
        return (items, baseTitle)
    }

    /// The saved templates as the result the template list tool answers with.
    private static func templatesValue(_ templates: NotesTemplateStore) -> Value {
        func value(_ summary: NotesTemplateSummary) -> Value {
            var object: [String: Value] = [
                "name": .string(summary.name),
                "description": .string(summary.description),
                "modified": .string(summary.modified),
            ]
            if let version = summary.schemaVersion {
                object["schemaVersion"] = .int(version)
            }
            return .object(object)
        }
        return .object(["templates": .array(templates.list().map(value))])
    }

    /// A validated template (plain JSON values) as an MCP value.
    static func templateValue(_ raw: Any) -> Value {
        if let dict = raw as? [String: Any] {
            return .object(dict.mapValues(templateValue))
        }
        if let list = raw as? [Any] {
            return .array(list.map(templateValue))
        }
        if let text = raw as? String {
            return .string(text)
        }
        if NotesTemplates.isBoolean(raw), let number = raw as? NSNumber {
            return .bool(number.boolValue)
        }
        if let number = raw as? NSNumber {
            let type = String(cString: number.objCType)
            if type == "d" || type == "f" {
                let double = number.doubleValue
                if double.rounded() == double, double >= Double(Int.min), double <= Double(Int.max) {
                    return .int(number.intValue)
                }
                return .double(double)
            }
            return .int(number.intValue)
        }
        if let flag = raw as? Bool {
            return .bool(flag)
        }
        if let int = raw as? Int {
            return .int(int)
        }
        if let double = raw as? Double {
            return .double(double)
        }
        return .null
    }

    /// An MCP value as plain JSON values for template validation and storage.
    /// Binary content is not JSON and becomes null, which validation refuses
    /// wherever a template needs a real value.
    static func templatePlain(_ value: Value) -> Any {
        switch value {
        case .string(let text): return text
        case .bool(let flag): return flag
        case .int(let int): return int
        case .double(let double): return double
        case .array(let list): return list.map(templatePlain)
        case .object(let object): return object.mapValues(templatePlain)
        case .null: return NSNull()
        default: return NSNull()
        }
    }

    /// The saved searches as the result the saved-search tools answer with.
    private static func savedSearchesValue(_ searches: [NotesSavedSearch]) -> Value {
        .object([
            "items": .array(
                searches.map { search in
                    .object(["id": .string(search.id), "name": .string(search.name), "query": .string(search.query)])
                }
            )
        ])
    }

    // MARK: - Changing

    static func writeTools(
        isEnabled: @escaping @Sendable () -> Bool,
        runner: any NotesScriptRunning,
        attachmentFolder: URL = NotesAttachmentFolder.defaultURL,
        downloadsGrant: NotesDownloadsGrant = NotesDownloadsGrant(),
        attachmentLocator: NotesAttachmentLocator? = nil,
        savedSearches: NotesSavedSearchStore = NotesSavedSearchStore(),
        templates: NotesTemplateStore = NotesTemplateStore(),
        mapper: any NotesIDMapping,
        traitLookup: @escaping NotesTraitLookup,
        exportAssetLookup: NotesExportAssetLookup? = nil,
        templateRecordLookup: NotesTemplateRecordLookup? = nil,
        attachmentGuard: NotesAttachmentGuard = .unreadable,
        recovery: any NotesRecovering = NotesRecoveryUnavailable(),
        rich: NotesRichRewrite? = nil,
        folderEngine: NotesFolderEngine = .unavailable,
        folderTree: any NotesFolderTreeReading = NoNotesFolderTree()
    ) -> [Tool] {
        let formatValue: JSONSchema =
            .string(
                description:
                    "How the text is written: plaintext shows it as written, and markdown converts it",
                default: .string(NotesContentFormat.plaintext.rawValue),
                enum: NotesContentFormat.allCases.map { .string($0.rawValue) }
            )
        let hashValue: JSONSchema =
            .string(description: "The contentHash that notes_get returned for the text that you are changing")
        // Like `NotesPrivateTools`, write tools that support `dryRun: true` stay offered as
        // read-only preview tools when "Allow tools that make changes" is off, and refuse actual
        // mutations in their handler.
        let dryRunOnly = !isEnabled()
        let dryRunOnlyNotice =
            dryRunOnly
            ? " \"Allow tools that make changes\" is off, so only a dry run (dryRun: true) can be used now."
            : ""
        let requireWriteAllowed: @Sendable (Bool) throws -> Void = { dryRun in
            guard !dryRun else { return }
            if dryRunOnly {
                try NotesWriteTools.requireEnabled(false)
            }
            try NotesWriteTools.requireEnabled(isEnabled())
        }
        return [
            Tool(
                name: "notes_update",
                description:
                    "Replace a note's text. It is refused unless expectedContentHash is the contentHash of the note's current text, so an edit never overwrites a newer one. The title becomes the first line, and the body follows it. \(lossNotice) \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "expectedContentHash": hashValue,
                        "body": .string(
                            description:
                                "The note's new contents, in the given format, up to \(NotesWriteInput.maximumBodyLength) characters"
                        ),
                        "title": .string(description: "The note's new title. Leave it out to keep the current title"),
                        "format": formatValue,
                        "linkify": NotesWriteTools.linkifyValue,
                    ],
                    required: ["id", "expectedContentHash", "body"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Update Note",
                    readOnlyHint: false,
                    destructiveHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let id = resolved.scriptID
                let note = try await fetchNote(id, runner: runner)
                let expected = try requiredString("expectedContentHash", in: arguments)
                let title = try string("title", in: arguments) ?? note.title
                let body = try requiredString("body", in: arguments)
                let contentFormat = try format(in: arguments)
                let linkify = try bool("linkify", in: arguments) ?? true
                let request = try NotesNoteRequest(
                    title: title,
                    body: body,
                    format: contentFormat,
                    folder: nil,
                    account: nil,
                    createMissingFolders: false,
                    linkify: linkify
                )
                let verdict = await NotesRewriteGuard.check(note, lookup: traitLookup)
                if let refusal = NotesRewriteGuard.refusal(verdict, tool: "notes_update") {
                    // A note that scripting would damage goes through Notes' own editor while that is on.
                    guard let rich, rich.isEnabled() else { throw refusal }
                    try NotesContentHash.requireCurrent(note, expected: expected)
                    let editArguments = NotesRichRewrite.updateArguments(
                        id: id,
                        expectedHash: expected,
                        title: title,
                        body: body,
                        format: contentFormat,
                        linkify: linkify,
                        existing: try await rich.paragraphCount(id)
                    )
                    return try await richResult(
                        try await rich.edit(editArguments),
                        id: id,
                        known: resolved,
                        mapper: mapper
                    )
                }
                try NotesContentHash.requireCurrent(note, expected: expected)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.updateNote(
                        id: id,
                        expectedPlainText: note.plainText,
                        bodyHTML: request.bodyHTML
                    )
                )
                return try await writeResult(fields, known: resolved, mapper: mapper)
            },

            Tool(
                name: "notes_append",
                description:
                    "Add text to the end of a note. Pass expectedContentHash to refuse the write when the note has changed since it was read; without it the write is unguarded, as passing unguarded: true also says (the Notes engine's --unguarded) and can't be combined with expectedContentHash. \(lossNotice) \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "text": .string(
                            description:
                                "The text to add, in the given format, up to \(NotesWriteInput.maximumBodyLength) characters"
                        ),
                        "format": formatValue,
                        "expectedContentHash": hashValue,
                        "unguarded": .boolean(
                            description:
                                "Write without the expectedContentHash check, as the Notes engine's --unguarded did. Can't be combined with expectedContentHash",
                            default: false
                        ),
                        "linkify": NotesWriteTools.linkifyValue,
                    ],
                    required: ["id", "text"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Append to Note",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let id = resolved.scriptID
                let text = try NotesWriteInput.validatedBody(try requiredString("text", in: arguments))
                // The engine's --unguarded: this tool's default, refused beside a hash.
                if try bool("unguarded", in: arguments) ?? false,
                    try string("expectedContentHash", in: arguments) != nil
                {
                    throw NotesWriteError.invalid("unguarded can't be combined with expectedContentHash")
                }
                let linkify = try bool("linkify", in: arguments) ?? true
                let contentFormat = try format(in: arguments)
                let html =
                    switch contentFormat {
                    case .plaintext: NotesHTML.html(fromPlainText: text, linkify: linkify)
                    case .markdown: NotesMarkdown.html(from: text, linkify: linkify)
                    }
                // The note is always read, so a rewrite that would lose structure is never made
                // whether or not the caller passed a hash.
                let note = try await fetchNote(id, runner: runner)
                let verdict = await NotesRewriteGuard.check(note, lookup: traitLookup)
                if let refusal = NotesRewriteGuard.refusal(verdict, tool: "notes_append") {
                    // A note that scripting would damage goes through Notes' own editor while that is on.
                    guard let rich, rich.isEnabled() else { throw refusal }
                    // Without a hash from the caller, the edit is held to the text read just now.
                    let hash = try string("expectedContentHash", in: arguments) ?? note.contentHash
                    try NotesContentHash.requireCurrent(note, expected: hash)
                    let editArguments = NotesRichRewrite.appendArguments(
                        id: id,
                        expectedHash: hash,
                        text: text,
                        format: contentFormat,
                        linkify: linkify,
                        // Where the new paragraphs start, for the format_text edits that keep Markdown's inline marks.
                        existing: contentFormat == .markdown ? try await rich.paragraphCount(id) : nil
                    )
                    return try await richResult(
                        try await rich.edit(editArguments),
                        id: id,
                        known: resolved,
                        mapper: mapper
                    )
                }
                var expected: String?
                if let hash = try string("expectedContentHash", in: arguments) {
                    try NotesContentHash.requireCurrent(note, expected: hash)
                    expected = note.plainText
                }
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.appendToNote(id: id, expectedPlainText: expected, additionHTML: html)
                )
                return try await writeResult(fields, known: resolved, mapper: mapper)
            },

            Tool(
                name: "notes_delete",
                description:
                    "Move a note to Recently Deleted in the Notes app, from which it can be restored for about 30 days. Nothing is erased for good. It is refused unless expectedContentHash is the contentHash of the note's current text; only a note locked with a password, which has none, is deleted without it. With dryRun, nothing is deleted: the result carries revisionBefore, and passing it back deletes the note only if it still has that text (and is still in folderIdentifier, when given) — the guarded two-step the Notes engine's notes_preview_trash and notes_trash take. \(changesNotice)\(dryRunOnlyNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "expectedContentHash": .string(
                            description:
                                "The contentHash that notes_get returned for the note. Required unless the note is locked with a password, or revisionBefore is passed instead"
                        ),
                        "folderIdentifier": .string(
                            description:
                                "The folder the note must still be in, as its UUID (@id) or x-coredata:// id from notes_folders; the delete is refused unless it is"
                        ),
                        "folder_identifier": .string(
                            description:
                                "The same folder as folderIdentifier, under the spelling the Notes engine took."
                        ),
                        "dryRun": .boolean(
                            description:
                                "Plan the delete without writing; the result carries revisionBefore for the real delete",
                            default: false
                        ),
                        "dry_run": .boolean(
                            description: "The same switch as dryRun, under the spelling the Notes engine took.",
                            default: false
                        ),
                        "revisionBefore": .string(
                            description:
                                "The revisionBefore a dryRun of this delete returned; the delete is refused unless the note still has that text"
                        ),
                        "revision_before": .string(
                            description: "The same token, under the spelling the Notes engine took."
                        ),
                    ],
                    required: ["id"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Delete Note",
                    readOnlyHint: dryRunOnly,
                    destructiveHint: !dryRunOnly,
                    openWorldHint: false
                )
            ) { arguments in
                let dryRun = try aliasedBool(["dryRun", "dry_run"], in: arguments) ?? false
                try requireWriteAllowed(dryRun)
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let id = resolved.scriptID
                let expectedArgument = try string("expectedContentHash", in: arguments)
                let revisionText = try aliasedString(["revisionBefore", "revision_before"], in: arguments)
                let folderIdentifier =
                    try aliasedString(["folderIdentifier", "folder_identifier"], in: arguments, caseInsensitive: true)
                var expected = expectedArgument
                if dryRun || revisionText != nil || folderIdentifier != nil {
                    let current = try await fetchNote(id, runner: runner)
                    if let folderIdentifier,
                        !(await moveFolderMatches(
                            folderIdentifier,
                            currentFolderID: current.folderID,
                            mapper: mapper
                        ))
                    {
                        throw NotesWriteError.invalid(
                            "the note is not in folder \(folderIdentifier) anymore"
                        )
                    }
                    if dryRun {
                        guard revisionText == nil, expectedArgument == nil else {
                            throw NotesWriteError.invalid(
                                "dryRun takes no revisionBefore or expectedContentHash"
                            )
                        }
                        var object: [String: Value] = [
                            "name": .string(current.title),
                            "dryRun": .bool(true),
                            "revisionBefore": .string(
                                NotesAttachmentTrash.tokenPrefix
                                    + (current.isPasswordProtected ? "locked" : current.contentHash)
                            ),
                        ]
                        object.merge(await identifiers(id, known: resolved, mapper: mapper)) { $1 }
                        if !current.folderID.isEmpty {
                            let folderUUIDs = await mapper.uuids(forResultIDs: [current.folderID])
                            object.merge(
                                NotesIdentifiers.fields(current.folderID, uuids: folderUUIDs, prefix: "folder")
                            ) { $1 }
                        }
                        return Value.object(object)
                    }
                    if let revisionText {
                        guard revisionText.hasPrefix(NotesAttachmentTrash.tokenPrefix) else {
                            throw NotesWriteError.invalid(
                                "revisionBefore is not a token from a dry-run delete; run it with dryRun first"
                            )
                        }
                        let tokenHash: String? =
                            revisionText == NotesAttachmentTrash.lockedToken
                            ? nil
                            : String(revisionText.dropFirst(NotesAttachmentTrash.tokenPrefix.count))
                        if revisionText == NotesAttachmentTrash.lockedToken,
                            !current.isPasswordProtected
                        {
                            throw NotesWriteError.stale
                        }
                        if let expectedArgument, expectedArgument != tokenHash {
                            throw NotesWriteError.invalid(
                                "Pass revisionBefore or expectedContentHash, not both unless they agree"
                            )
                        }
                        expected = tokenHash
                    }
                }
                let (fields, snapshot) = try await deleteReviewedNote(
                    id,
                    expected: expected,
                    runner: runner,
                    attachmentGuard: attachmentGuard
                )
                var object: [String: Value] = ["deleted": .string(id), "name": .string(fields.dropFirst().first ?? "")]
                object.merge(await identifiers(id, known: resolved, mapper: mapper)) { $1 }
                return Value.object(backupFields(object, snapshot))
            },

            Tool(
                name: "notes_move",
                description:
                    "Move a note into a folder that exists. The note's ids can change when it moves to another account, so use the ids in the result. A note in Recently Deleted that has attachments is taken out through Notes' own recover code (as notes_recover does, which needs Private Notes features), because Notes marks the attachments of a note that scripting moves out and removes them when it quits; that takes about 30 seconds and the destination must be in the note's own account. For any other note with attachments, their details are saved first (attachmentBackup) and checked afterwards, and an error says if one was lost. With dryRun, nothing moves: the result carries revisionBefore, and passing it back moves the note only if it is still in the same folder with the same text. folderIdentifier additionally refuses unless the note is still in that folder. Without either, the move is unguarded, as passing unguarded: true also says (the Notes engine's --unguarded); unguarded can't be combined with dryRun or revisionBefore. This is the guarded two-step the Notes engine's notes_move_reviewed takes. \(changesNotice)\(dryRunOnlyNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "folder": .string(
                            description:
                                "The destination folder, written as Parent/Child, or its UUID or x-coredata:// id from notes_folders"
                        ),
                        "account": accountValue,
                        "folderIdentifier": .string(
                            description:
                                "The folder the note must still be in, as its UUID (@id) or x-coredata:// id from notes_folders; the move is refused unless it is"
                        ),
                        "dryRun": .boolean(
                            description:
                                "Plan the move without writing; the result carries revisionBefore for the real move",
                            default: false
                        ),
                        "revisionBefore": .string(
                            description:
                                "The revisionBefore a dryRun of this move returned; the move is refused unless the note is unchanged since"
                        ),
                        "revision_before": .string(
                            description: "The same token, under the spelling the Notes engine took."
                        ),
                        "dry_run": .boolean(
                            description: "The same switch as dryRun, under the spelling the Notes engine took.",
                            default: false
                        ),
                        "folder_identifier": .string(
                            description:
                                "The same folder as folderIdentifier, under the spelling the Notes engine took."
                        ),
                        "unguarded": .boolean(
                            description:
                                "Move without the dryRun/revisionBefore check, as the Notes engine's --unguarded did. Can't be combined with dryRun or revisionBefore",
                            default: false
                        ),
                    ],
                    required: ["id", "folder"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Move Note",
                    readOnlyHint: dryRunOnly,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let dryRun = try aliasedBool(["dryRun", "dry_run"], in: arguments) ?? false
                try requireWriteAllowed(dryRun)
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let target = try NotesOrganizeInput.moveTarget(try requiredString("folder", in: arguments))
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let destination = try await NotesOrganizeInput.resolvedMove(
                    target,
                    account: account,
                    mapper: mapper,
                    runner: runner
                )
                let revisionText = try aliasedString(["revisionBefore", "revision_before"], in: arguments)
                let folderIdentifier =
                    try aliasedString(["folderIdentifier", "folder_identifier"], in: arguments, caseInsensitive: true)
                // The engine's --unguarded: the move's default here, refused beside a guard.
                if try bool("unguarded", in: arguments) ?? false, dryRun || revisionText != nil {
                    throw NotesWriteError.invalid("unguarded can't be combined with dryRun or revisionBefore")
                }
                if dryRun || revisionText != nil || folderIdentifier != nil {
                    let current = try await fetchNote(resolved.scriptID, runner: runner)
                    if let folderIdentifier,
                        !(await moveFolderMatches(
                            folderIdentifier,
                            currentFolderID: current.folderID,
                            mapper: mapper
                        ))
                    {
                        throw NotesWriteError.invalid(
                            "the note is not in folder \(folderIdentifier) anymore"
                        )
                    }
                    if dryRun {
                        guard revisionText == nil else {
                            throw NotesWriteError.invalid("dryRun takes no revisionBefore")
                        }
                        var object: [String: Value] = [
                            "name": .string(current.title),
                            "dryRun": .bool(true),
                            "revisionBefore": .string(
                                encodeMoveRevision(
                                    MoveRevision(
                                        note: resolved.scriptID,
                                        folder: current.folderID,
                                        hash: current.contentHash
                                    )
                                )
                            ),
                        ]
                        object.merge(await identifiers(resolved.scriptID, known: resolved, mapper: mapper)) { $1 }
                        return Value.object(object)
                    }
                    if let revisionText {
                        let revision: MoveRevision
                        do {
                            revision = try decodeMoveRevision(revisionText)
                        } catch let error as MoveRevisionError {
                            throw NotesWriteError.invalid(error.message)
                        }
                        guard revision.note == resolved.scriptID else {
                            throw NotesWriteError.invalid(
                                "revisionBefore was issued for a different note"
                            )
                        }
                        guard revision.folder == current.folderID else {
                            throw NotesWriteError.invalid(
                                "the note is no longer in the folder it was in for the dry run; "
                                    + "run the move with dryRun again"
                            )
                        }
                        guard revision.hash == current.contentHash else {
                            throw NotesWriteError.stale
                        }
                    }
                }
                let (fields, snapshot) = try await guardedMove(
                    resolved,
                    destination: destination,
                    account: account,
                    runner: runner,
                    attachmentGuard: attachmentGuard,
                    recovery: recovery
                )
                guard fields.count >= 3 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var object: [String: Value] = ["name": .string(fields[1]), "folder": .string(fields[2])]
                object.merge(await identifiers(fields[0], known: resolved, mapper: mapper)) { $1 }
                return Value.object(backupFields(object, snapshot))
            },

            Tool(
                name: "notes_rename_folder",
                description:
                    "Rename a folder in the Notes app. It is an error if a folder beside it has the new name. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "folder": .string(description: "The folder, written as Parent/Child"),
                        "newName": .string(
                            description:
                                "The new name, up to \(NotesFolderPath.maximumNameLength) characters, without \"/\""
                        ),
                        "account": accountValue,
                    ],
                    required: ["folder", "newName"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Rename Note Folder",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let givenPath = try NotesOrganizeInput.requiredFolderPath(try requiredString("folder", in: arguments))
                let newName = try NotesWriteInput.validatedFolderName(try requiredString("newName", in: arguments))
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let path = try await NotesFolderResolver.resolvedPath(givenPath, account: account, runner: runner)
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.renameFolder(account: account, folder: path, newName: newName)
                )
                var object: [String: Value] = ["name": .string(fields.dropFirst().first ?? "")]
                object.merge(await identifiers(fields.first ?? "", mapper: mapper)) { $1 }
                return Value.object(object)
            },

            Tool(
                name: "notes_delete_folder",
                description:
                    "Delete a folder in the Notes app, with the folders inside it. A folder that holds notes or folders is refused unless deleteContents is true; then every note in it and in its folders first goes to Recently Deleted with notes_delete's checks (attachments backed up and watched), and the run stops before any folder is deleted if a note can't be moved safely. The folders are then deleted deepest first, once Notes has saved the notes' move (it waits up to 90 seconds for that, and otherwise says to run it again). The result lists the notes moved (notesTrashed, with their backups) and the folders deleted (foldersDeleted). An account's default folder, Recently Deleted, smart folders and shared folders are never deleted. It needs iMCP+ Helper and is refused, with nothing changed, without it. The Notes app may keep showing a deleted folder until it relaunches. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "folder": .string(description: "The folder, written as Parent/Child"),
                        "deleteContents": .boolean(
                            description:
                                "Move the notes in the folder and its folders to Recently Deleted, and delete those folders too",
                            default: false
                        ),
                        "account": accountValue,
                    ],
                    required: ["folder"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Delete Note Folder",
                    readOnlyHint: false,
                    destructiveHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let givenPath = try NotesOrganizeInput.requiredFolderPath(try requiredString("folder", in: arguments))
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let path = try await NotesFolderResolver.resolvedPath(givenPath, account: account, runner: runner)
                return try await deleteFolder(
                    path,
                    account: account,
                    deleteContents: try bool("deleteContents", in: arguments) ?? false,
                    runner: runner,
                    mapper: mapper,
                    attachmentGuard: attachmentGuard,
                    engine: folderEngine,
                    folderTree: folderTree
                )
            },

            Tool(
                name: "notes_batch_delete",
                description:
                    "Move up to \(NotesOrganizeInput.maximumBatch) notes to Recently Deleted. Each note needs the contentHash of its current text in expectedContentHashes, except a note locked with a password, which has none. Each note has its own result, so one that fails or changed since it was read doesn't stop the others. With dryRun, nothing is deleted: the result carries items, each with ifRevision and ifFolderIdentifier, and passing those items back deletes each note only if it still matches. This is the guarded two-step the Notes engine's notes_preview_batch and notes_apply_batch take for trash. \(changesNotice)\(dryRunOnlyNotice)",
                inputSchema: .object(
                    properties: [
                        "ids": .array(description: "The notes' UUIDs or x-coredata:// ids", items: .string()),
                        "expectedContentHashes": .object(
                            description:
                                "The contentHash that notes_get returned for each note, keyed by the note's id as given in ids. Required for every note that isn't locked with a password",
                            additionalProperties: .schema(.string())
                        ),
                        "items": .array(
                            description:
                                "The items a dryRun returned, unchanged: identifier, ifRevision, and ifFolderIdentifier for each note. Pass items or ids, not both",
                            items: .object(
                                properties: [
                                    "identifier": .string(description: "The note's UUID"),
                                    "ifRevision": .string(description: "The token the dry run returned for this note"),
                                    "ifFolderIdentifier": .string(
                                        description: "The folder the note must still be in"
                                    ),
                                ],
                                required: ["identifier", "ifRevision", "ifFolderIdentifier"],
                                additionalProperties: false
                            )
                        ),
                        "dryRun": .boolean(
                            description:
                                "Plan the delete without writing; the result carries items for the real delete",
                            default: false
                        ),
                        "dry_run": .boolean(
                            description: "The same switch as dryRun, under the spelling the Notes engine took.",
                            default: false
                        ),
                    ],
                    required: [],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Delete Notes",
                    readOnlyHint: dryRunOnly,
                    destructiveHint: !dryRunOnly,
                    openWorldHint: false
                )
            ) { arguments in
                let dryRun = try aliasedBool(["dryRun", "dry_run"], in: arguments) ?? false
                try requireWriteAllowed(dryRun)
                let guardItems = try batchGuardItems(in: arguments)
                let hasIDs = arguments["ids"].map { !$0.isNull } ?? false
                if guardItems != nil && hasIDs {
                    throw NotesWriteError.invalid("Pass items or ids, not both")
                }
                if dryRun && guardItems != nil {
                    throw NotesWriteError.invalid("dryRun takes ids, not items")
                }
                let references = try NotesOrganizeInput.validatedNoteReferences(
                    guardItems.map { $0.map(\.identifier) } ?? (try strings("ids", in: arguments) ?? [])
                )
                let hashes = try noteHashes("expectedContentHashes", in: arguments)
                let resolved = await mapper.resolve(references, kind: .note)
                if dryRun {
                    let hasHashes = arguments["expectedContentHashes"].map { !$0.isNull } ?? false
                    if hasHashes {
                        throw NotesWriteError.invalid("dryRun takes no expectedContentHashes")
                    }
                    var items: [Value] = []
                    for (reference, outcome) in zip(references, resolved) {
                        do {
                            let note = try outcome.get()
                            let current = try await fetchNote(note.scriptID, runner: runner)
                            let token =
                                NotesAttachmentTrash.tokenPrefix
                                + (current.isPasswordProtected ? "locked" : current.contentHash)
                            items.append(
                                await batchDryItem(
                                    resolved: note,
                                    current: current,
                                    token: token,
                                    mapper: mapper
                                )
                            )
                        } catch {
                            items.append(
                                .object([
                                    "id": .string(reference.text),
                                    "error": .string(error.localizedDescription),
                                ])
                            )
                        }
                    }
                    return Value.object(["dryRun": .bool(true), "items": .array(items)])
                }
                var results: [Value] = []
                for index in references.indices {
                    let reference = references[index]
                    let outcome = resolved[index]
                    do {
                        let note = try outcome.get()
                        let expected: String?
                        if let guardItems {
                            let item = guardItems[index]
                            let current = try await fetchNote(note.scriptID, runner: runner)
                            guard
                                await moveFolderMatches(
                                    item.ifFolderIdentifier,
                                    currentFolderID: current.folderID,
                                    mapper: mapper
                                )
                            else {
                                throw NotesWriteError.invalid(
                                    "the note is not in folder \(item.ifFolderIdentifier) anymore"
                                )
                            }
                            if item.ifRevision == NotesAttachmentTrash.lockedToken,
                                !current.isPasswordProtected
                            {
                                throw NotesWriteError.stale
                            }
                            expected = try trashTokenHash(item.ifRevision)
                        } else {
                            expected = hashes[reference.text]
                        }
                        let (_, snapshot) = try await deleteReviewedNote(
                            note.scriptID,
                            expected: expected,
                            runner: runner,
                            attachmentGuard: attachmentGuard
                        )
                        var object: [String: Value] = ["id": .string(reference.text), "ok": true]
                        object.merge(await identifiers(note.scriptID, known: note, mapper: mapper)) { $1 }
                        results.append(.object(backupFields(object, snapshot)))
                    } catch {
                        results.append(
                            ["id": .string(reference.text), "ok": false, "error": .string(error.localizedDescription)]
                        )
                    }
                }
                return batch(results)
            },

            Tool(
                name: "notes_batch_move",
                description:
                    "Move up to \(NotesOrganizeInput.maximumBatch) notes into a folder that exists. Each note has its own result. A note in Recently Deleted that has attachments is taken out through Notes' own recover code (see notes_recover; it needs Private Notes features, takes about 30 seconds per note, and the folder must be in the note's own account), because Notes loses the attachments of a note that scripting moves out. With dryRun, nothing moves: the result carries items, each with ifRevision and ifFolderIdentifier, and passing those items back moves each note only if it still matches. This is the guarded two-step the Notes engine's notes_preview_batch and notes_apply_batch take for move. \(changesNotice)\(dryRunOnlyNotice)",
                inputSchema: .object(
                    properties: [
                        "ids": .array(description: "The notes' UUIDs or x-coredata:// ids", items: .string()),
                        "folder": .string(
                            description:
                                "The destination folder, written as Parent/Child, or its UUID or x-coredata:// id from notes_folders"
                        ),
                        "account": accountValue,
                        "items": .array(
                            description:
                                "The items a dryRun returned, unchanged: identifier, ifRevision, and ifFolderIdentifier for each note. Pass items or ids, not both",
                            items: .object(
                                properties: [
                                    "identifier": .string(description: "The note's UUID"),
                                    "ifRevision": .string(description: "The token the dry run returned for this note"),
                                    "ifFolderIdentifier": .string(
                                        description: "The folder the note must still be in"
                                    ),
                                ],
                                required: ["identifier", "ifRevision", "ifFolderIdentifier"],
                                additionalProperties: false
                            )
                        ),
                        "dryRun": .boolean(
                            description: "Plan the move without writing; the result carries items for the real move",
                            default: false
                        ),
                        "dry_run": .boolean(
                            description: "The same switch as dryRun, under the spelling the Notes engine took.",
                            default: false
                        ),
                    ],
                    required: ["folder"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Move Notes",
                    readOnlyHint: dryRunOnly,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let dryRun = try aliasedBool(["dryRun", "dry_run"], in: arguments) ?? false
                try requireWriteAllowed(dryRun)
                let guardItems = try batchGuardItems(in: arguments)
                let hasIDs = arguments["ids"].map { !$0.isNull } ?? false
                if guardItems != nil && hasIDs {
                    throw NotesWriteError.invalid("Pass items or ids, not both")
                }
                if dryRun && guardItems != nil {
                    throw NotesWriteError.invalid("dryRun takes ids, not items")
                }
                let references = try NotesOrganizeInput.validatedNoteReferences(
                    guardItems.map { $0.map(\.identifier) } ?? (try strings("ids", in: arguments) ?? [])
                )
                let target = try NotesOrganizeInput.moveTarget(try requiredString("folder", in: arguments))
                let account = try string("account", in: arguments).map(NotesWriteInput.validatedAccount)
                let destination = try await NotesOrganizeInput.resolvedMove(
                    target,
                    account: account,
                    mapper: mapper,
                    runner: runner
                )
                let resolved = await mapper.resolve(references, kind: .note)
                if dryRun {
                    var items: [Value] = []
                    for (reference, outcome) in zip(references, resolved) {
                        do {
                            let note = try outcome.get()
                            let current = try await fetchNote(note.scriptID, runner: runner)
                            let token = encodeMoveRevision(
                                MoveRevision(
                                    note: note.scriptID,
                                    folder: current.folderID,
                                    hash: current.contentHash
                                )
                            )
                            items.append(
                                await batchDryItem(
                                    resolved: note,
                                    current: current,
                                    token: token,
                                    mapper: mapper
                                )
                            )
                        } catch {
                            items.append(
                                .object([
                                    "id": .string(reference.text),
                                    "error": .string(error.localizedDescription),
                                ])
                            )
                        }
                    }
                    return Value.object(["dryRun": .bool(true), "items": .array(items)])
                }
                var results: [Value] = []
                for index in references.indices {
                    let reference = references[index]
                    let outcome = resolved[index]
                    do {
                        let note = try outcome.get()
                        if let guardItems {
                            let item = guardItems[index]
                            let current = try await fetchNote(note.scriptID, runner: runner)
                            let revision: MoveRevision
                            do {
                                revision = try decodeMoveRevision(item.ifRevision)
                            } catch let error as MoveRevisionError {
                                throw NotesWriteError.invalid(error.message)
                            }
                            guard revision.note == note.scriptID else {
                                throw NotesWriteError.invalid(
                                    "ifRevision was issued for a different note"
                                )
                            }
                            guard revision.folder == current.folderID else {
                                throw NotesWriteError.invalid(
                                    "the note is no longer in the folder it was in for the dry run"
                                )
                            }
                            guard revision.hash == current.contentHash else {
                                throw NotesWriteError.stale
                            }
                            guard
                                await moveFolderMatches(
                                    item.ifFolderIdentifier,
                                    currentFolderID: current.folderID,
                                    mapper: mapper
                                )
                            else {
                                throw NotesWriteError.invalid(
                                    "the note is not in folder \(item.ifFolderIdentifier) anymore"
                                )
                            }
                        }
                        let (fields, snapshot) = try await guardedMove(
                            note,
                            destination: destination,
                            account: account,
                            runner: runner,
                            attachmentGuard: attachmentGuard,
                            recovery: recovery
                        )
                        var object: [String: Value] = ["id": .string(reference.text), "ok": true]
                        object.merge(await identifiers(fields.first ?? note.scriptID, known: note, mapper: mapper)) {
                            $1
                        }
                        results.append(.object(backupFields(object, snapshot)))
                    } catch {
                        results.append(
                            ["id": .string(reference.text), "ok": false, "error": .string(error.localizedDescription)]
                        )
                    }
                }
                return batch(results)
            },

            Tool(
                name: "notes_add_attachment",
                description:
                    "Attach a file to the end of a note. Give the absolute path of a file inside the attachments folder (\(attachmentFolder.path)), or the file's contents as base64 with its name. Paths outside that folder are refused. With dryRun, nothing is attached: the result reports the file's sha256 and size, as the Notes engine's notes_preview_attach_file does. folderIdentifier refuses unless the note is still in that folder. The result carries the saved copy's sha256 and size. \(changesNotice)\(dryRunOnlyNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "path": .string(
                            description: "The absolute path of the file to attach, inside \(attachmentFolder.path)"
                        ),
                        "macPath": .string(
                            description:
                                "The same path as path, under the spelling the Notes engine took; still restricted to \(attachmentFolder.path)"
                        ),
                        "mac_path": .string(
                            description: "The same path as path, under the spelling the Notes engine took."
                        ),
                        "base64": .string(description: "The file's contents, base64 encoded, in place of path"),
                        "dataBase64": .string(
                            description: "The same contents as base64, under the spelling the Notes engine took."
                        ),
                        "data_base64": .string(
                            description: "The same contents as base64, under the spelling the Notes engine took."
                        ),
                        "filename": .string(description: "The file's name, with its extension, for base64 contents"),
                        "uti": .string(
                            description:
                                "Accepted for compatibility with the Notes engine's attach tools; Notes infers the type from the file itself"
                        ),
                        "folderIdentifier": .string(
                            description:
                                "Refuse unless the note is still in this folder, by its @id or x-coredata:// id from notes_folders"
                        ),
                        "folder_identifier": .string(
                            description:
                                "The same folder as folderIdentifier, under the spelling the Notes engine took."
                        ),
                        "dryRun": .boolean(
                            description: "Validate and report sha256 and size without attaching anything",
                            default: false
                        ),
                        "dry_run": .boolean(
                            description: "The same switch as dryRun, under the spelling the Notes engine took.",
                            default: false
                        ),
                    ],
                    required: ["id"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Add Note Attachment",
                    readOnlyHint: dryRunOnly,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let dryRun = try aliasedBool(["dryRun", "dry_run"], in: arguments) ?? false
                try requireWriteAllowed(dryRun)
                let resolved = try await requiredNote(in: arguments, mapper: mapper)
                let id = resolved.scriptID
                let folderIdentifierArgument = try string("folderIdentifier", in: arguments)
                let folderIdentifierEngineArgument = try string("folder_identifier", in: arguments)
                if let folderIdentifier = folderIdentifierArgument ?? folderIdentifierEngineArgument {
                    let current = try await fetchNote(id, runner: runner)
                    guard
                        await moveFolderMatches(
                            folderIdentifier,
                            currentFolderID: current.folderID,
                            mapper: mapper
                        )
                    else {
                        throw NotesWriteError.invalid(
                            "the note is not in folder \(folderIdentifier) anymore"
                        )
                    }
                }
                _ = try string("uti", in: arguments)
                let givenPath = try aliasedString(["path", "macPath", "mac_path"], in: arguments)
                let encoded = try aliasedString(["base64", "dataBase64", "data_base64"], in: arguments)
                if givenPath != nil, encoded != nil {
                    throw NotesWriteError.invalid("Give path or base64, not both")
                }
                var path: String
                var cleanup: URL?
                if let givenPath {
                    let absolute = try NotesOrganizeInput.validatedPath(givenPath, called: "path")
                    path = try NotesAttachmentFolder.resolveExisting(absolute, in: attachmentFolder)
                } else if let encoded {
                    let staged = try NotesAttachmentStaging.stage(
                        base64: encoded,
                        filename: try requiredString("filename", in: arguments)
                    )
                    path = staged.path
                    cleanup = staged.deletingLastPathComponent()
                } else {
                    throw NotesWriteError.invalid("give path or base64")
                }
                defer { cleanup.map { try? FileManager.default.removeItem(at: $0) } }
                let digest = try NotesAttachmentStaging.digest(of: URL(fileURLWithPath: path))
                if dryRun {
                    return [
                        "dryRun": .bool(true),
                        "sha256": .string(digest.sha256),
                        "size": .int(digest.bytes),
                        "filename": .string(URL(fileURLWithPath: path).lastPathComponent),
                        "note": .object(await identifiers(id, known: resolved, mapper: mapper)),
                    ] as Value
                }
                let fields = try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.addAttachment(id: id, path: path)
                )
                return [
                    "identifier": .string(fields.first ?? ""), "name": .string(fields.dropFirst().first ?? ""),
                    "sha256": .string(digest.sha256), "size": .int(digest.bytes),
                    "note": .object(await identifiers(id, known: resolved, mapper: mapper)),
                ] as Value
            },

            Tool(
                name: "notes_save_attachment",
                description:
                    "Have the Notes app save one of a note's attachments to a new file inside the attachments folder (\(attachmentFolder.path)), or, with inDownloads, inside the person's real Downloads folder (\(downloadsGrant.expectedFolder.path)). Downloads writes go through the folder grant in iMCP+ Settings (Notes), and are refused while there is none; they never fall back to iMCP+'s own container. With inDownloads and no path, the attachment is named by identifier alone (identifier, or attachmentId): the note it belongs to is found in the Notes database, the file takes the attachment's sanitized name, and a name that is taken gets \" 2\", \" 3\", and so on instead of replacing anything. That is the Notes engine's notes_save_to_downloads, which this replaces, so with inDownloads pass identifier and leave out id and path. Otherwise give the note's id, the attachment's id, and an absolute path inside the chosen folder; paths outside that folder, and paths of files that already exist, are refused. List the attachment ids with notes_list_attachments. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "id": idValue,
                        "attachmentId": .string(
                            description:
                                "The attachment's id: the x-coredata:// id from notes_list_attachments, or the UUID that notes_attachments reports as @id. With inDownloads and no path, this alone names the attachment to save"
                        ),
                        "identifier": .string(
                            description:
                                "The attachment's identifier alone, for an inDownloads save with no path: the spelling the Notes engine's notes_save_to_downloads took"
                        ),
                        "attachmentIdentifier": .string(
                            description: "The same attachment identifier as identifier"
                        ),
                        "attachment_identifier": .string(
                            description: "The same attachment identifier as identifier"
                        ),
                        "path": .string(
                            description:
                                "The absolute path of the new file to write, inside \(attachmentFolder.path), or inside \(downloadsGrant.expectedFolder.path) with inDownloads. Leave it out only with inDownloads, to save by identifier alone"
                        ),
                        "inDownloads": .boolean(
                            description:
                                "Write inside the person's real Downloads folder (\(downloadsGrant.expectedFolder.path)) instead of the attachments folder",
                            default: false
                        ),
                    ],
                    required: [],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Save Note Attachment",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let inDownloads = try bool("inDownloads", in: arguments) ?? false
                if let givenPath = try string("path", in: arguments)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !givenPath.isEmpty
                {
                    let id = try await requiredNote(in: arguments, mapper: mapper).scriptID
                    let attachment = try await requiredAttachment(in: arguments, mapper: mapper)
                    let validated = try NotesOrganizeInput.validatedPath(givenPath, called: "path")
                    if inDownloads {
                        return try await withDownloadsGrant(downloadsGrant) { folder in
                            let path = try NotesAttachmentFolder.resolveNew(validated, in: folder)
                            guard !NotesAttachmentFolder.entryExists(atPath: path) else {
                                throw NotesWriteError.invalid("a file already exists at path")
                            }
                            let saved = try await saveAttachmentFile(
                                id: id,
                                attachment: attachment,
                                path: path,
                                runner: runner
                            )
                            return ["saved": .string(saved.saved), "name": .string(saved.name)] as Value
                        }
                    }
                    let path = try NotesAttachmentFolder.resolveNew(validated, in: attachmentFolder)
                    guard !NotesAttachmentFolder.entryExists(atPath: path) else {
                        throw NotesWriteError.invalid("a file already exists at path")
                    }
                    let saved = try await saveAttachmentFile(id: id, attachment: attachment, path: path, runner: runner)
                    return ["saved": .string(saved.saved), "name": .string(saved.name)] as Value
                }
                guard inDownloads else {
                    throw NotesWriteError.invalid("path is required unless inDownloads saves by identifier alone")
                }
                guard let locator = attachmentLocator else {
                    throw NotesWriteError.invalid(
                        "saving an attachment by identifier alone needs the Notes database lookup, which isn't available here; give id, attachmentId, and path instead"
                    )
                }
                let identifier =
                    try string("identifier", in: arguments)
                    ?? string("attachmentIdentifier", in: arguments)
                    ?? string("attachment_identifier", in: arguments)
                    ?? string("attachmentId", in: arguments)
                guard let identifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines), !identifier.isEmpty
                else {
                    throw NotesWriteError.invalid(
                        "identifier is required to save to Downloads without a path; give the attachment's identifier, or give id, attachmentId, and path"
                    )
                }
                guard let located = try await locator(identifier) else {
                    throw NotesWriteError.invalid(
                        "no attachment has the identifier \(identifier); use notes_attachments to find it"
                    )
                }
                let filename = NotesExportFilename.sanitize(located.fileName, fallback: "Attachment")
                return try await withDownloadsGrant(downloadsGrant) { folder in
                    let path = NotesDownloadsWriter(directory: folder).availableURL(named: filename).path
                    let saved = try await saveAttachmentFile(
                        id: located.noteScriptID,
                        attachment: located.attachmentScriptID,
                        path: path,
                        runner: runner
                    )
                    return [
                        "path": .string(path),
                        "filename": .string(URL(fileURLWithPath: path).lastPathComponent),
                        "identifier": .string(identifier),
                        "note": .object(
                            await identifiers(located.noteScriptID, known: nil, mapper: mapper)
                        ),
                        "saved": .string(saved.saved),
                        "name": .string(saved.name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : saved.name),
                    ] as Value
                }
            },

            Tool(
                name: "notes_export_to_downloads",
                description:
                    "Export notes to a new Markdown, HTML, or JSON file in the person's real Downloads folder (\(downloadsGrant.expectedFolder.path)), up to \(NotesExportLimits.maximumNotes) notes, and never replace a file: a name that is taken gets \" 2\", \" 3\", and so on. The write goes through the Downloads folder grant in iMCP+ Settings (Notes), and is refused while there is none; it never falls back to iMCP+'s own container. The file's contents take the Notes engine's export shapes: Markdown headed by each note's title, id, folder, and modified date, JSON as a format/count/notes envelope, and HTML with each note's attachment files embedded as data (a file that is missing or too large keeps its reference and is named in notEmbeddedAttachments). With template (a saved template's name, or standard-markdown), the Markdown is rendered with that template instead, as the Notes engine's export --template rendered it: format must be markdown or omitted, the file keeps the usual title naming with a .md suffix, attachment files the template copies (assets mode copy, the default) are written beside it in the template's assets folder (\"<file stem>.assets\" by default), and the result carries the template name, the asset paths, and any rendering warnings. A templated body is built from each note's database record — its blocks, runs, tags, and attachment placement — with tables decoded to rows and drawings decoded to SVG asset files; a table or drawing that can't be decoded is omitted with a table_decode_failed or drawing_decode_failed warning, and an attachment whose file this export could not read is omitted with a missing_asset warning naming it. A note whose record can't be read falls back to its scripting Markdown body, with its attachment files fetched as before. Name the notes by id (UUID, x-coredata:// id, or the numeric id the engine's export took), or give a folder or folderId to export its notes, newest first. One note names the file for its title, several notes name it Notes Export, and a folder names it for the folder. This is iMCP+'s own answer to the Notes engine's notes_export_notes tool, which it replaces. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "format": .string(
                            description: "The export format",
                            enum: NotesExportFormat.allCases.map { .string($0.rawValue) }
                        ),
                        "template": .string(
                            description:
                                "A saved Markdown export template's name, or standard-markdown, to render the export with; implies Markdown",
                            minLength: 1,
                            maxLength: 64
                        ),
                        "ids": .array(
                            description:
                                "Notes to export, by UUID, x-coredata:// id, or numeric id, at most \(NotesExportLimits.maximumNotes)",
                            items: .string()
                        ),
                        "identifiers": .array(
                            description:
                                "The same notes as ids, under the spelling the Notes engine's export_notes took (UUID or numeric id)",
                            items: .string()
                        ),
                        "folder": .string(description: "A folder to export, written as Parent/Child, in place of ids"),
                        "folderId": folderIDValue,
                        "account": accountValue,
                        "limit": .integer(
                            description: "The most notes to export from a folder",
                            default: .int(NotesExportLimits.maximumNotes),
                            minimum: 1,
                            maximum: NotesExportLimits.maximumNotes
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Export Notes to Downloads",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                // Refuse before reading any note: a write with no grant writes nothing anywhere,
                // and a missing or invalid template renders nothing.
                try await withDownloadsGrant(downloadsGrant) { _ in () }
                let exportTemplate = try exportTemplate(
                    in: arguments,
                    templates: templates
                )
                let format =
                    exportTemplate.template != nil ? NotesExportFormat.markdown : try exportFormat(in: arguments)
                let selection = try await exportItems(
                    from: arguments,
                    runner: runner,
                    mapper: mapper,
                    maximum: NotesExportLimits.maximumNotes,
                    folderLimitDefault: NotesExportLimits.maximumNotes
                )
                var assetsByNoteID: [String: [NotesExportAsset]] = [:]
                var notEmbedded: [String] = []
                if format == .html, let exportAssetLookup {
                    for item in selection.items where !item.isPasswordProtected && item.attachmentCount > 0 {
                        do {
                            assetsByNoteID[item.id] = try await exportAssetLookup(item.id)
                        } catch {
                            // The references stay, and the note is named in the result.
                            if !notEmbedded.contains(item.title) { notEmbedded.append(item.title) }
                        }
                    }
                }
                if let template = exportTemplate.template {
                    // A note with a database record carries its own attachment
                    // files; the scripting asset fetch serves only the notes
                    // that fall back to their Markdown body.
                    let fetchFallbackAssets = templateHasFileAttachmentRules(template)
                    let resolved = await templateRecords(
                        for: selection.items,
                        lookup: templateRecordLookup,
                        fallbackAssets: { id in
                            guard fetchFallbackAssets, let exportAssetLookup else { return [] }
                            // No files for this note: it is named as a
                            // missing_asset warning below, not linked.
                            return (try? await exportAssetLookup(id)) ?? []
                        }
                    )
                    let filename = NotesExportFilename.fileName(baseTitle: selection.baseTitle, format: .markdown)
                    let written = try await withDownloadsGrant(downloadsGrant) { folder in
                        let writer = NotesDownloadsWriter(directory: folder)
                        let planned = writer.availableURL(named: filename)
                        let stem = NotesExportFilename.split(planned.lastPathComponent).stem
                        let rendered = try NotesTemplateExporter.render(
                            template: template,
                            records: resolved.records,
                            exportStem: stem,
                            outputParent: folder
                        )
                        guard rendered.markdown.utf8.count <= NotesExportLimits.maximumBytes else {
                            throw NotesWriteError.invalid(
                                "This export is larger than 96 MiB; export fewer notes at a time."
                            )
                        }
                        let url = try writer.write(
                            Data(rendered.markdown.utf8),
                            named: planned.lastPathComponent
                        )
                        return (url, rendered)
                    }
                    var warnings = written.1.warnings
                    if templateHasFileAttachmentRules(template) {
                        warnings += missingTemplateAssetWarnings(resolved.fallbackMissingItems)
                    }
                    var result: [String: Value] = [
                        "path": .string(written.0.path),
                        "filename": .string(written.0.lastPathComponent),
                        "format": .string(format.rawValue),
                        "count": .int(selection.items.count),
                        "template": .string(exportTemplate.name ?? written.1.templateName),
                    ]
                    if !written.1.assets.isEmpty {
                        result["assets"] = .array(written.1.assets.map(Value.string))
                    }
                    if !warnings.isEmpty { result["warnings"] = templateWarningsValue(warnings) }
                    return Value.object(result)
                }
                let exported = try NotesExporter.downloadsExport(
                    selection.items,
                    as: format,
                    title: selection.baseTitle,
                    assetsByNoteID: assetsByNoteID
                )
                for name in exported.notEmbeddedAttachments where !notEmbedded.contains(name) {
                    notEmbedded.append(name)
                }
                let content = exported.content
                guard content.utf8.count <= NotesExportLimits.maximumBytes else {
                    throw NotesWriteError.invalid("This export is larger than 96 MiB; export fewer notes at a time.")
                }
                let filename = NotesExportFilename.fileName(baseTitle: selection.baseTitle, format: format)
                let written = try await withDownloadsGrant(downloadsGrant) { folder in
                    try NotesDownloadsWriter(directory: folder).write(Data(content.utf8), named: filename)
                }
                var result: [String: Value] = [
                    "path": .string(written.path),
                    "filename": .string(written.lastPathComponent),
                    "format": .string(format.rawValue),
                    "count": .int(selection.items.count),
                ]
                if !notEmbedded.isEmpty {
                    result["notEmbeddedAttachments"] = .array(notEmbedded.map(Value.string))
                }
                return Value.object(result)
            },

            Tool(
                name: "notes_save_saved_search",
                description:
                    "Save a named Boolean search, in the Notes query syntax notes_fetch's structuredQuery takes, or update the saved search id names. The name and query are trimmed and must not be empty, and the query must parse. At most \(NotesSavedSearchStore.maximumCount) saved searches are kept. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "id": .string(
                            description: "The saved search to update, from notes_list_saved_searches; omit to add one",
                            maxLength: 64
                        ),
                        "name": .string(description: "The saved search's name", minLength: 1, maxLength: 120),
                        "query": .string(description: "The Boolean Notes query", minLength: 1, maxLength: 4096),
                    ],
                    required: ["name", "query"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Save a Saved Search",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                let searches = try savedSearches.save(
                    id: try string("id", in: arguments),
                    name: try requiredString("name", in: arguments),
                    query: try requiredString("query", in: arguments)
                )
                return savedSearchesValue(searches)
            },

            Tool(
                name: "notes_delete_saved_search",
                description:
                    "Delete one saved search, by the id notes_list_saved_searches reports. An id that names no saved search deletes nothing. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "id": .string(description: "The saved search to delete", minLength: 1, maxLength: 64)
                    ],
                    required: ["id"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Delete a Saved Search",
                    readOnlyHint: false,
                    destructiveHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                return savedSearchesValue(try savedSearches.delete(id: try requiredString("id", in: arguments)))
            },

            Tool(
                name: "notes_save_template",
                description:
                    "Validate and save a Markdown export template under a lowercase slug name (a letter or digit, then letters, digits, - or _, at most 64 characters), as the object given — overrides extending standard-markdown are kept as given. Replacing a saved template needs force: true. The built-in standard-markdown cannot be saved over. At most 256 KiB, schema version 1. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description: "The template's slug name; standard-markdown is reserved for the built-in",
                            minLength: 1,
                            maxLength: 64
                        ),
                        "template": .object(
                            description:
                                "The template to save, as an object (schemaVersion 1, optional rule overrides extending standard-markdown)",
                            properties: [:],
                            additionalProperties: true
                        ),
                        "force": .boolean(
                            description: "Replace the saved template of this name instead of refusing",
                            default: false
                        ),
                    ],
                    required: ["name", "template"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Save Template",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                guard let given = arguments["template"], given.objectValue != nil else {
                    throw NotesWriteError.invalid("template must be an object")
                }
                guard let dict = templatePlain(given) as? [String: Any] else {
                    throw NotesWriteError.invalid("template must be an object")
                }
                let receipt = try templates.save(
                    name: try requiredString("name", in: arguments),
                    template: dict,
                    force: try bool("force", in: arguments) ?? false
                )
                return templateValue(receipt)
            },

            Tool(
                name: "notes_delete_template",
                description:
                    "Delete one saved Markdown export template, by its slug name. The built-in standard-markdown cannot be deleted. \(changesNotice)",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description: "The saved template to delete",
                            minLength: 1,
                            maxLength: 64
                        )
                    ],
                    required: ["name"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Delete Template",
                    readOnlyHint: false,
                    destructiveHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                try NotesWriteTools.requireEnabled(isEnabled())
                return templateValue(try templates.delete(try requiredString("name", in: arguments)))
            },
        ]
    }

    // MARK: - Results

    static func fetchNote(_ id: String, runner: any NotesScriptRunning) async throws -> NotesScriptNote {
        let fields = try await runner.run(NotesOrganizeScripts.source, calling: NotesOrganizeScripts.getNote(id))
        return try NotesScriptNote(fields: fields)
    }

    /// Deletes a note only while it still holds the text behind the caller's hash. The note is read
    /// to compare the hash, and the script compares the text again in the run that deletes it.
    /// A note with attachments has them saved first and read again afterwards, and a background watch
    /// then clears any mark Notes puts on them while the note sits in Recently Deleted.
    static func deleteReviewedNote(
        _ id: String,
        expected: String?,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> ([String], NotesAttachmentSnapshot?) {
        let note = try await fetchNote(id, runner: runner)
        let text = try NotesContentHash.requireCurrentForDelete(note, expected: expected)
        let saved = try await attachmentGuard.snapshot(
            scriptID: id,
            title: note.title,
            action: "trash",
            scriptAttachmentCount: note.attachmentCount
        )
        return try await trashNote(
            id,
            title: note.title,
            expectedPlainText: text,
            saved: saved,
            runner: runner,
            attachmentGuard: attachmentGuard
        )
    }

    /// Moves a note to Recently Deleted with Notes' own delete while its plain text is still `expectedPlainText`
    /// (nil for a note locked with a password, which has none), then reads its attachments in `saved` again and
    /// starts the background watch that clears any mark Notes puts on them.
    static func trashNote(
        _ id: String,
        title: String,
        expectedPlainText: String?,
        saved: NotesAttachmentSnapshot?,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> ([String], NotesAttachmentSnapshot?) {
        let fields = try await runner.run(
            NotesOrganizeScripts.source,
            calling: NotesOrganizeScripts.deleteNote(id, expectedPlainText: expectedPlainText)
        )
        guard var snapshot = saved else { return (fields, nil) }
        snapshot = attachmentGuard.startTrashWatch(snapshot, title: title)
        snapshot.warning = try await attachmentGuard.verify(
            snapshot,
            title: title,
            action: "Moving to Recently Deleted"
        )
        return (fields, snapshot)
    }

    /// Moves a note. A note in Recently Deleted that has attachments leaves it through `NotesRecover`, because
    /// Notes marks the attachments of a note that scripting moves out. Any other note with attachments has them
    /// saved first and read again afterwards.
    static func guardedMove(
        _ note: NotesResolved,
        destination: (path: NotesFolderPath, folderID: String?),
        account: String?,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard,
        recovery: any NotesRecovering
    ) async throws -> ([String], NotesAttachmentSnapshot?) {
        let current = try? await fetchNote(note.scriptID, runner: runner)
        let title = current?.title ?? note.scriptID
        if try await attachmentGuard.attachmentsLeavingRecentlyDeleted(
            scriptID: note.scriptID,
            title: title,
            folderName: current?.folder,
            scriptAttachmentCount: current?.attachmentCount ?? 0
        ) != nil {
            let outcome = try await recovery.recover(
                scriptID: note.scriptID,
                title: title,
                to: NotesRecover.Destination(
                    path: destination.folderID == nil ? destination.path.components.joined(separator: "/") : nil,
                    folderID: destination.folderID,
                    account: account
                )
            )
            return ([outcome.scriptID, outcome.title, outcome.folder], outcome.snapshot)
        }
        let saved = try await attachmentGuard.snapshot(
            scriptID: note.scriptID,
            title: title,
            action: "move",
            scriptAttachmentCount: current?.attachmentCount
        )
        let fields = try await runner.run(
            NotesOrganizeScripts.source,
            calling: NotesOrganizeScripts.moveNote(
                id: note.scriptID,
                account: account,
                folder: destination.path,
                folderID: destination.folderID
            )
        )
        guard var snapshot = saved else { return (fields, nil) }
        snapshot.warning = try await attachmentGuard.verify(
            snapshot,
            scriptID: fields.first,
            title: title,
            action: "Moving"
        )
        return (fields, snapshot)
    }

    /// The result of an update or append that went through `notes_edit`: its own result, the route, and both ids.
    private static func richResult(
        _ result: [String: Any],
        id: String,
        known: NotesResolved,
        mapper: any NotesIDMapping
    ) async throws -> Value {
        // A change through NotesShared uploads only after a nudge (see NotesUploadNudge).
        NotesUploadNudge.shared.noteWritten(ids: [id])
        guard case .object(var object) = try NotesPrivateArguments.value(result) else {
            throw NotesWriteError.scriptFailed("notes_edit returned an unexpected answer")
        }
        object["route"] = "notes_edit"
        object.merge(await identifiers(id, known: known, mapper: mapper)) { $1 }
        return .object(object)
    }

    static func backupFields(_ object: [String: Value], _ snapshot: NotesAttachmentSnapshot?) -> [String: Value] {
        guard let snapshot else { return object }
        var copy = object
        copy["attachmentsChecked"] = .int(snapshot.rows.count)
        copy["attachmentBackup"] = .string(snapshot.backup.path)
        if let warning = snapshot.warning {
            copy["attachmentsVerified"] = false
            copy["warning"] = .string(warning)
        }
        if let seconds = snapshot.watchSeconds {
            copy["attachmentWatch"] = .string(NotesAttachmentGuard.watchNotice(seconds: seconds))
        }
        return copy
    }

    static func noteValue(_ note: NotesScriptNote, uuids: [String: String]) -> [String: Value] {
        var object: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "NoteDigitalDocument",
            "name": .string(note.title),
            "folder": .string(note.folder),
            "account": .string(note.account),
            "locked": .bool(note.isPasswordProtected),
            "shared": .bool(note.isShared),
            "attachmentCount": .int(note.attachmentCount),
        ]
        object.merge(NotesIdentifiers.fields(note.id, uuids: uuids)) { $1 }
        if !note.folderID.isEmpty {
            object.merge(NotesIdentifiers.fields(note.folderID, uuids: uuids, prefix: "folder")) { $1 }
        }
        if let created = NotesDates.iso(note.created) { object["dateCreated"] = .string(created) }
        if let modified = NotesDates.iso(note.modified) { object["dateModified"] = .string(modified) }
        if !note.isPasswordProtected {
            object["text"] = .string(note.plainText)
            object["contentHash"] = .string(note.contentHash)
        }
        return object
    }

    private static func summaries(_ notes: [NotesScriptSummary], name: String, uuids: [String: String]) -> Value {
        [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": .string(name),
            "numberOfItems": .int(notes.count),
            "itemListElement": .array(
                notes.map { note in
                    var object: [String: Value] = [
                        "@type": "NoteDigitalDocument",
                        "name": .string(note.title),
                        "folder": .string(note.folder),
                    ]
                    object.merge(NotesIdentifiers.fields(note.id, uuids: uuids)) { $1 }
                    if !note.folderID.isEmpty {
                        object.merge(NotesIdentifiers.fields(note.folderID, uuids: uuids, prefix: "folder")) { $1 }
                    }
                    if let modified = NotesDates.iso(note.modified) { object["dateModified"] = .string(modified) }
                    return Value.object(object)
                }
            ),
        ]
    }

    private static func batch(_ results: [Value]) -> Value {
        let failed = results.filter { $0.objectValue?["ok"]?.boolValue == false }.count
        return [
            "succeeded": .int(results.count - failed), "failed": .int(failed), "results": .array(results),
        ] as Value
    }

    private static func writeResult(
        _ fields: [String],
        known: NotesResolved,
        mapper: any NotesIDMapping
    ) async throws -> Value {
        guard fields.count >= 3 else { throw NotesWriteError.scriptFailed("Notes returned an unexpected answer") }
        var object: [String: Value] = [
            "name": .string(fields[1]),
            "dateModified": .string(NotesDates.iso(NotesDates.date(fromLocalISO: fields[2])) ?? fields[2]),
        ]
        object.merge(await identifiers(fields[0], known: known, mapper: mapper)) { $1 }
        return Value.object(object)
    }

    /// Whether the folder identifier the caller named is the folder the note is in now.
    /// The identifier may be the folder's UUID or its scripting id.
    private static func moveFolderMatches(
        _ folderIdentifier: String,
        currentFolderID: String,
        mapper: any NotesIDMapping
    ) async -> Bool {
        let text = folderIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == currentFolderID { return true }
        guard let target = try? NotesOrganizeInput.moveTarget(text),
            case .folder(let reference) = target
        else { return false }
        if let resolvedFolder = try? await mapper.resolve(reference, kind: .folder),
            resolvedFolder.scriptID == currentFolderID
        {
            return true
        }
        let uuids = await mapper.uuids(forResultIDs: [currentFolderID])
        return uuids[currentFolderID].map { $0.caseInsensitiveCompare(text) == .orderedSame } ?? false
    }

    /// One reviewed batch item, as a dry run returns it and an apply takes it back.
    private struct BatchGuardItem {
        var identifier: String
        var ifRevision: String
        var ifFolderIdentifier: String
    }

    /// The reviewed items of a batch apply, or `nil` when the caller drives the batch by ids instead.
    private static func batchGuardItems(in arguments: [String: Value]) throws -> [BatchGuardItem]? {
        guard let raw = arguments["items"], !raw.isNull else { return nil }
        guard let array = raw.arrayValue else {
            throw NotesWriteError.invalid(
                "items must be a list of {identifier, ifRevision, ifFolderIdentifier}"
            )
        }
        guard (1 ... 100).contains(array.count) else {
            throw NotesWriteError.invalid("items must have 1 to 100 entries")
        }
        return try array.enumerated().map { index, element in
            guard let object = element.objectValue,
                let identifier = object["identifier"]?.stringValue, !identifier.isEmpty,
                let revision = object["ifRevision"]?.stringValue, !revision.isEmpty,
                let folder = object["ifFolderIdentifier"]?.stringValue, !folder.isEmpty
            else {
                throw NotesWriteError.invalid(
                    "items[\(index)] needs identifier, ifRevision, and ifFolderIdentifier"
                )
            }
            return BatchGuardItem(identifier: identifier, ifRevision: revision, ifFolderIdentifier: folder)
        }
    }

    /// The hash a delete token carries, or `nil` for a locked note's token.
    private static func trashTokenHash(_ token: String) throws -> String? {
        guard token.hasPrefix(NotesAttachmentTrash.tokenPrefix) else {
            throw NotesWriteError.invalid(
                "ifRevision is not a token from a dry-run delete; run it with dryRun first"
            )
        }
        return token == NotesAttachmentTrash.lockedToken
            ? nil
            : String(token.dropFirst(NotesAttachmentTrash.tokenPrefix.count))
    }

    /// One dry-run batch item: the note's identifiers and name, its folder, and its token.
    private static func batchDryItem(
        resolved: NotesResolved,
        current: NotesScriptNote,
        token: String,
        mapper: any NotesIDMapping
    ) async -> Value {
        var object: [String: Value] = [
            "name": .string(current.title),
            "ifRevision": .string(token),
        ]
        object.merge(await identifiers(resolved.scriptID, known: resolved, mapper: mapper)) { $1 }
        if !current.folderID.isEmpty {
            object.merge(
                NotesIdentifiers.fields(
                    current.folderID,
                    uuids: await mapper.uuids(forResultIDs: [current.folderID]),
                    prefix: "folder"
                )
            ) { $1 }
            if let folderIdentifier = object["folderIdentifier"]?.stringValue {
                object["ifFolderIdentifier"] = .string(folderIdentifier)
            }
        }
        return .object(object)
    }

    /// The fields that name the note or folder `scriptID`, with its UUID when the database has one.
    /// A row that the script just made can be missing from the database for a moment, so that's retried
    /// when the id is not one the caller named.
    private static func identifiers(
        _ scriptID: String,
        known: NotesResolved? = nil,
        mapper: any NotesIDMapping
    ) async -> [String: Value] {
        if let known, known.scriptID == scriptID, let uuid = known.uuid {
            return NotesIdentifiers.fields(scriptID, uuids: [:], uuid: uuid)
        }
        let isNew = known.map { $0.scriptID != scriptID } ?? false
        let uuids = await mapper.uuids(forResultIDs: [scriptID], awaitingNew: isNew)
        return NotesIdentifiers.fields(scriptID, uuids: uuids)
    }

    /// Has the Notes app save one attachment to `path`, translating the scripting failure the
    /// app gives for kinds it cannot save (a scanned document is one).
    private static func saveAttachmentFile(
        id: String,
        attachment: String,
        path: String,
        runner: any NotesScriptRunning
    ) async throws -> (saved: String, name: String) {
        let fields: [String]
        do {
            fields = try await runner.run(
                NotesOrganizeScripts.source,
                calling: NotesOrganizeScripts.saveAttachment(id: id, attachmentID: attachment, path: path)
            )
        } catch NotesWriteError.scriptFailed(let message) where message.contains("AppleEvent handler failed") {
            throw NotesWriteError.scriptFailed(
                "\(message). Notes' scripting interface cannot save every kind of attachment (a scanned document is one). To read a scan, use notes_fetch_image: it returns a page as an image, or the PDF with original=true"
            )
        }
        return (path, fields.dropFirst().first ?? "")
    }

    /// Runs a Downloads write inside the grant's scope, worded as a tool refusal while the
    /// grant is missing or unusable, so nothing is ever written to the container folder instead.
    private static func withDownloadsGrant<T>(
        _ grant: NotesDownloadsGrant,
        _ operation: (URL) async throws -> T
    ) async throws -> T {
        do {
            return try await grant.withAccess(operation)
        } catch let failure as NotesDownloadsGrant.Failure {
            throw NotesWriteError.invalid(failure.description)
        }
    }

    // MARK: - Arguments

    private static func requiredNote(
        in arguments: [String: Value],
        mapper: any NotesIDMapping
    ) async throws -> NotesResolved {
        let reference = try NotesOrganizeInput.validatedNoteReference(try requiredString("id", in: arguments))
        return try await mapper.resolve(reference, kind: .note)
    }

    /// The attachment's scripting id. `notes_attachments` reports a database UUID as `@id` and
    /// `notes_list_attachments` the x-coredata:// id, so a UUID is translated and anything else is passed on as given.
    static func requiredAttachment(
        in arguments: [String: Value],
        mapper: any NotesIDMapping
    ) async throws -> String {
        let given = try requiredString("attachmentId", in: arguments).trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: given) != nil else { return given }
        return try await mapper.resolve(.uuid(given.uppercased()), kind: .attachment).scriptID
    }

    private static func string(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let string = value.stringValue else { throw NotesWriteError.invalid("\(name) must be a string") }
        return string
    }

    private static func requiredString(_ name: String, in arguments: [String: Value]) throws -> String {
        guard let string = try string(name, in: arguments) else { throw NotesWriteError.invalid("\(name) is required") }
        return string
    }

    private static func bool(_ name: String, in arguments: [String: Value]) throws -> Bool? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let bool = value.boolValue else { throw NotesWriteError.invalid("\(name) must be true or false") }
        return bool
    }

    /// A boolean under any of its spellings (camelCase and the engine's
    /// snake_case). Both given and disagreeing refuses, so a schema default
    /// beside an agent-set value can never silently turn a preview into a
    /// write; agreeing repeats are one value.
    private static func aliasedBool(_ names: [String], in arguments: [String: Value]) throws -> Bool? {
        var agreed: Bool?
        for name in names {
            guard let value = try bool(name, in: arguments) else { continue }
            if let agreed, agreed != value {
                throw NotesWriteError.invalid("Pass \(names.joined(separator: " or ")), not both.")
            }
            agreed = value
        }
        return agreed
    }

    /// A string under any of its spellings, on the same terms as `aliasedBool`.
    private static func aliasedString(
        _ names: [String],
        in arguments: [String: Value],
        caseInsensitive: Bool = false
    ) throws -> String? {
        var agreed: String?
        for name in names {
            guard let value = try string(name, in: arguments) else { continue }
            if let agreed {
                let same =
                    caseInsensitive
                    ? agreed.caseInsensitiveCompare(value) == .orderedSame
                    : agreed == value
                guard same else {
                    throw NotesWriteError.invalid("Pass \(names.joined(separator: " or ")), not both.")
                }
            } else {
                agreed = value
            }
        }
        return agreed
    }

    private static func int(_ name: String, in arguments: [String: Value]) throws -> Int? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let int = value.intValue else { throw NotesWriteError.invalid("\(name) must be a whole number") }
        return int
    }

    private static func strings(_ name: String, in arguments: [String: Value]) throws -> [String]? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let array = value.arrayValue else { throw NotesWriteError.invalid("\(name) must be a list of strings") }
        return try array.map {
            guard let string = $0.stringValue else {
                throw NotesWriteError.invalid("\(name) must be a list of strings")
            }
            return string
        }
    }

    /// An object of content hashes keyed by note id, with each key written as `NotesReference.text` is.
    private static func noteHashes(_ name: String, in arguments: [String: Value]) throws -> [String: String] {
        guard let value = arguments[name], !value.isNull else { return [:] }
        let wrong = NotesWriteError.invalid("\(name) must be an object of content hashes keyed by note id")
        guard let object = value.objectValue else { throw wrong }
        var hashes: [String: String] = [:]
        for (id, hash) in object {
            guard let hash = hash.stringValue else { throw wrong }
            hashes[try NotesOrganizeInput.validatedNoteReference(id).text] = hash
        }
        return hashes
    }

    private static func format(in arguments: [String: Value]) throws -> NotesContentFormat {
        guard let name = try string("format", in: arguments) else { return .plaintext }
        guard let format = NotesContentFormat(rawValue: name) else {
            let choices = NotesContentFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw NotesWriteError.invalid("format must be one of: \(choices)")
        }
        return format
    }
}

/// The one folder that `notes_add_attachment` reads from and `notes_save_attachment` writes to.
///
/// Both tools take a path from the caller, so without a boundary a client could attach
/// any file iMCP can read to a note, or have Notes write anywhere iMCP can. A path is
/// accepted only when, after symbolic links and `..` are resolved, it is inside this folder.
enum NotesAttachmentFolder {
    /// `Documents/iMCP Notes Attachments` in iMCP's own container.
    static var defaultURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iMCP+ Notes Attachments", isDirectory: true)
    }

    private static func resolvedFolder(_ folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The path of an existing file to attach, or throws when it is outside `folder`.
    static func resolveExisting(_ path: String, in folder: URL = defaultURL) throws -> String {
        let root = try resolvedFolder(folder)
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(root + "/") else { throw outside(folder) }
        return resolved
    }

    /// Returns true if any directory entry (including a dangling symlink) exists at `path`.
    static func entryExists(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// The path of a file to create, or throws when it would land outside `folder`.
    /// The folder that holds it is resolved, so a symbolic link in the way is followed and judged.
    static func resolveNew(_ path: String, in folder: URL = defaultURL) throws -> String {
        let root = try resolvedFolder(folder)
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw outside(folder) }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        guard parent == root || parent.hasPrefix(root + "/") else { throw outside(folder) }
        let candidate = URL(fileURLWithPath: parent).appendingPathComponent(name).path
        // Reject symlinks (including dangling ones) at the target path itself.
        var st = stat()
        if lstat(candidate, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw outside(folder)
        }
        return candidate
    }

    private static func outside(_ folder: URL) -> NotesWriteError {
        NotesWriteError.invalid(
            "path must be inside the attachments folder, \(folder.path). Put the file there to attach it, or save into it."
        )
    }
}

/// Writes the contents of an attachment to a file that the Notes app can then read.
enum NotesAttachmentStaging {
    static let maximumBytes = 25 * 1024 * 1024

    /// A file name with no folders in it, or throws.
    static func safeFilename(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
            !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw NotesWriteError.invalid("filename must be a file name without folders")
        }
        return name
    }

    /// Decodes `base64` into a new file named `filename` in a new temporary folder, and returns the file.
    static func stage(base64: String, filename: String) throws -> URL {
        let filename = try safeFilename(filename)
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw NotesWriteError.invalid("base64 isn't valid base64")
        }
        guard data.count <= maximumBytes else {
            throw NotesWriteError.invalid("the file can have at most \(maximumBytes / 1024 / 1024) MB")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "imcp-notes-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(filename)
        try data.write(to: file)
        return file
    }

    /// The size and SHA-256 of the file at `url`, streamed in chunks and
    /// refused past `maximumBytes`: the path route to an attach carries the
    /// base64 route's cap without loading the file whole just to hash it.
    static func digest(of url: URL) throws -> (sha256: String, bytes: Int) {
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
            size > maximumBytes
        {
            throw NotesWriteError.invalid("the file can have at most \(maximumBytes / 1024 / 1024) MB")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw NotesWriteError.scriptFailed(
                "could not read the file to attach: \(error.localizedDescription)"
            )
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var bytes = 0
        do {
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                bytes += chunk.count
                guard bytes <= maximumBytes else {
                    throw NotesWriteError.invalid("the file can have at most \(maximumBytes / 1024 / 1024) MB")
                }
                hasher.update(data: chunk)
            }
        } catch let error as NotesWriteError {
            throw error
        } catch {
            throw NotesWriteError.scriptFailed(
                "could not read the file to attach: \(error.localizedDescription)"
            )
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), bytes)
    }
}

// MARK: - Deleting a folder

/// The Notes engine's delete of one empty folder, which `notes_delete_folder` uses.
///
/// Notes' scripting `delete` leaves an iCloud folder in place without an error (seen on macOS 27.3,
/// 2026-12-02), so the folder itself is deleted by the engine in iMCP Helper, which deletes only an empty
/// ordinary folder and refuses the rest.
struct NotesFolderEngine: Sendable {
    typealias Call = @Sendable (_ tool: String, _ arguments: [String: Value]) async throws -> EngineResult

    static let tool = "notes_cli"

    /// Why the engine can't be used now, or nil when it can.
    var unavailableReason: @Sendable () -> String?
    var call: Call
    /// How often, and how many times, a folder delete asks again while Notes hasn't yet saved the move of the notes
    /// it just put in Recently Deleted. Notes saves a scripted move on its own schedule, which is usually seconds
    /// but can be longer, and the engine reads the saved database.
    var saveRetries = 30
    var retryInterval: Duration = .seconds(3)
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    static let unavailable = NotesFolderEngine(
        unavailableReason: { "this copy of iMCP+ has no Notes engine" },
        call: { _, _ in throw EngineError("iMCP+ Helper isn't available.") }
    )

    static func catalog(_ catalog: EngineCatalog) -> NotesFolderEngine {
        NotesFolderEngine(
            unavailableReason: { catalog.callUnavailableReason(tool, engine: EngineCatalog.notesEngine) },
            call: { tool, arguments in
                try await catalog.callTool(tool, engine: EngineCatalog.notesEngine, arguments: arguments)
            }
        )
    }
}

/// Why `notes_delete_folder` stopped, with what it had done by then.
struct NotesFolderDeleteError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

extension NotesOrganizeTools {
    static let folderRelaunchNotice =
        "The Notes app may keep showing a deleted folder until it relaunches."

    /// Deletes the folder at `path` and the folders inside it.
    ///
    /// Nothing changes until every check has passed: the engine answers, the folder isn't the default folder,
    /// Recently Deleted, a smart folder or a shared one, and (with `deleteContents`) every note in the tree has
    /// been read and its attachments backed up. Then each note goes to Recently Deleted with `notes_delete`'s
    /// code, and the run stops at the first one that can't. Last, the folders are deleted deepest first, each
    /// through the engine's dry run and then its apply, which must report the folder's tombstone as verified.
    static func deleteFolder(
        _ path: NotesFolderPath,
        account: String?,
        deleteContents: Bool,
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping,
        attachmentGuard: NotesAttachmentGuard,
        engine: NotesFolderEngine,
        folderTree: any NotesFolderTreeReading
    ) async throws -> Value {
        if let reason = engine.unavailableReason() {
            throw NotesFolderDeleteError(
                message:
                    "Nothing was changed. Notes' scripting can't delete an iCloud folder, so iMCP+ deletes folders through iMCP+ Helper, which isn't available: \(reason)."
            )
        }
        let fields = try await runner.run(
            NotesOrganizeScripts.source,
            calling: NotesOrganizeScripts.folderToDelete(account: account, folder: path, deleteContents: deleteContents)
        )
        guard fields.count >= 4 else { throw NotesWriteError.scriptFailed("Notes returned an unexpected answer") }
        let (folderID, name) = (fields[0], fields[1])
        if NotesFolderNames.isRecentlyDeleted(name) {
            throw NotesFolderDeleteError(message: "Nothing was changed. Recently Deleted can't be deleted.")
        }
        let tree: [NotesFolderRecord]
        do {
            tree = try await folderTree.folderTree(ofFolder: folderID)
        } catch {
            throw NotesFolderDeleteError(
                message:
                    "Nothing was changed. iMCP+ reads the folder from the Notes database to delete it, and could not (\(error.localizedDescription)). \(NotesAttachmentGuard.accessAdvice)"
            )
        }
        try requireDeletable(tree, name: name)
        try await requireEngineAnswers(engine)

        // Every note is read and backed up before anything changes.
        var notes: [(id: String, title: String, text: String?, saved: NotesAttachmentSnapshot?)] = []
        if deleteContents {
            let listed = try await runner.run(
                NotesOrganizeScripts.source,
                calling: NotesOrganizeScripts.folderNoteTree(account: account, folder: path)
            )
            for start in stride(from: 0, to: listed.count - listed.count % 3, by: 3) {
                let id = listed[start]
                do {
                    let note = try await fetchNote(id, runner: runner)
                    let saved = try await attachmentGuard.snapshot(
                        scriptID: id,
                        title: note.title,
                        action: "delete folder",
                        scriptAttachmentCount: note.attachmentCount
                    )
                    notes.append((id, note.title, note.isPasswordProtected ? nil : note.plainText, saved))
                } catch {
                    throw NotesFolderDeleteError(
                        message:
                            "Nothing was changed. \"\(listed[start + 1])\" in the folder could not be read and backed up first: \(error.localizedDescription)"
                    )
                }
            }
        }

        var trashed: [Value] = []
        for note in notes {
            do {
                let (_, snapshot) = try await trashNote(
                    note.id,
                    title: note.title,
                    expectedPlainText: note.text,
                    saved: note.saved,
                    runner: runner,
                    attachmentGuard: attachmentGuard
                )
                var object: [String: Value] = ["name": .string(note.title)]
                object.merge(await identifiers(note.id, mapper: mapper)) { $1 }
                trashed.append(.object(backupFields(object, snapshot)))
            } catch {
                throw NotesFolderDeleteError(
                    message:
                        "Stopped at \"\(note.title)\" (\(note.id)): \(error.localizedDescription) No folder was deleted. \(trashedSummary(trashed))"
                )
            }
        }

        var deleted: [Value] = []
        // Deepest first, so that each folder is empty when its turn comes.
        let order = tree.enumerated().sorted { ($0.element.depth, $0.offset) > ($1.element.depth, $1.offset) }
        for record in order.map(\.element) {
            do {
                try await deleteEmptyFolder(record, engine: engine, waitingForSave: !trashed.isEmpty)
                deleted.append(["identifier": .string(record.identifier), "name": .string(record.title)])
            } catch {
                let done = deleted.compactMap { $0.objectValue?["name"]?.stringValue }
                let folders =
                    done.isEmpty
                    ? "No folder was deleted." : "Folders deleted before it: \(done.joined(separator: ", "))."
                throw NotesFolderDeleteError(
                    message:
                        "Stopped at the folder \"\(record.title)\" (\(record.identifier)): \(error.localizedDescription) \(folders) \(trashedSummary(trashed))"
                )
            }
        }

        var object: [String: Value] = [
            "deleted": .string(folderID), "name": .string(name),
            "notes": .int(Int(fields[2]) ?? 0), "folders": .int(Int(fields[3]) ?? 0),
            "notesTrashed": .array(trashed), "foldersDeleted": .array(deleted),
            "notice": .string(folderRelaunchNotice),
        ]
        object.merge(NotesIdentifiers.fields(folderID, uuids: [:], uuid: tree[0].identifier)) { $1 }
        return .object(object)
    }

    /// Refuses a tree that holds a folder the engine must not be asked to delete, or one it can't name.
    private static func requireDeletable(_ tree: [NotesFolderRecord], name: String) throws {
        guard let top = tree.first, top.depth == 0 else {
            throw NotesFolderDeleteError(
                message: "Nothing was changed. The Notes database has no folder \"\(name)\" (it may have been deleted)."
            )
        }
        for record in tree {
            let label = "\"\(record.title.isEmpty ? name : record.title)\""
            let refusal: String? =
                if record.isMarkedForDeletion {
                    "\(label) is already deleted"
                } else if record.isSmart {
                    "\(label) is a smart folder"
                } else if record.folderType == 1 {
                    "\(label) is Recently Deleted"
                } else if record.folderType != 0 {
                    "\(label) is a folder that Notes manages itself"
                } else if record.isShared {
                    "\(label) is shared, or inside a shared folder"
                } else if record.identifier.isEmpty || record.title.isEmpty || record.accountIdentifier.isEmpty {
                    "the Notes database doesn't name \(label) fully"
                } else {
                    nil
                }
            if let refusal { throw NotesFolderDeleteError(message: "Nothing was changed: \(refusal).") }
        }
    }

    /// Asks the engine for rmfolder's help, which changes nothing, so that a helper that doesn't answer stops the
    /// call before any note is moved.
    private static func requireEngineAnswers(_ engine: NotesFolderEngine) async throws {
        let help: EngineResult
        do {
            help = try await engine.call(NotesFolderEngine.tool, ["args": ["rmfolder", "--help"]])
        } catch {
            throw NotesFolderDeleteError(
                message:
                    "Nothing was changed. iMCP+ Helper's Notes engine didn't answer, and iMCP+ deletes folders through it: \(error.localizedDescription)"
            )
        }
        let envelope = help.structuredContent?.objectValue ?? [:]
        let answered = !help.isError && envelope["succeeded"]?.boolValue != false
        guard answered || engineText(help).contains("rmfolder") else {
            throw NotesFolderDeleteError(
                message:
                    "Nothing was changed. iMCP+ Helper's Notes engine can't delete folders: \(engineMessage(help, payload: nil))"
            )
        }
    }

    /// Deletes one empty folder through the engine: a dry run for its revision, then the apply with that revision,
    /// whose receipt must report the folder's tombstone as verified.
    ///
    /// When this run moved notes to Recently Deleted, a dry run refused only because the database still has notes in
    /// the folder is asked again: Notes saves a scripted move a little later, and quitting Notes to make it save would
    /// let it delete attachments the trash watch is still clearing marks from.
    private static func deleteEmptyFolder(
        _ record: NotesFolderRecord,
        engine: NotesFolderEngine,
        waitingForSave: Bool
    ) async throws {
        var args = [
            "rmfolder", "--private", "--json", record.identifier, "--if-title", record.title,
            "--if-account-identifier", record.accountIdentifier,
        ]
        if let parent = record.parentIdentifier {
            args += ["--if-parent-identifier", parent]
        } else {
            args.append("--if-root")
        }
        let dryRun: [String: Value] = ["args": .array((args + ["--dry-run"]).map { .string($0) })]
        var attempt = 0
        let plan: [String: Value]
        while true {
            do {
                plan = try engineReceipt(await engine.call(NotesFolderEngine.tool, dryRun))
                break
            } catch let error as NotesFolderDeleteError where waitingForSave && holdsUnsavedNotes(error.message) {
                guard attempt < engine.saveRetries else {
                    let waited = engine.retryInterval * engine.saveRetries
                    throw NotesFolderDeleteError(
                        message:
                            "Notes hasn't yet saved the move of its notes to Recently Deleted (iMCP+ waited \(waited.formatted(.units(allowed: [.seconds])))), so the database still lists notes in it. Run notes_delete_folder again in a minute or two; the notes already moved stay in Recently Deleted. Don't quit Notes to hurry it."
                    )
                }
                attempt += 1
                try await engine.pause(engine.retryInterval)
            }
        }
        guard let revision = receiptValue("revisionBefore", in: .object(plan))?.stringValue, !revision.isEmpty else {
            throw NotesFolderDeleteError(message: "The engine's dry run gave no revision, so nothing was deleted.")
        }
        let apply: [String: Value] = ["args": .array((args + ["--if-revision", revision]).map { .string($0) })]
        let applied = try engineReceipt(await engine.call(NotesFolderEngine.tool, apply))
        let verified = receiptValue("tombstoneVerified", in: .object(applied))
        guard verified?.boolValue == true else {
            let shown = verified.map { "\($0)" } ?? "missing"
            throw NotesFolderDeleteError(
                message:
                    "The engine ran the delete but did not verify it (tombstoneVerified is \(shown)). Check the folder in Notes after it relaunches."
            )
        }
    }

    /// Whether the engine refused a folder because the database still lists notes in it.
    static func holdsUnsavedNotes(_ message: String) -> Bool {
        message.contains(" note(s)")
    }

    /// The receipt in an engine result, or an error with the engine's message when the call failed.
    static func engineReceipt(_ result: EngineResult) throws -> [String: Value] {
        let envelope = result.structuredContent?.objectValue ?? [:]
        var payload = envelope["result"]?.objectValue
        if payload == nil, let stdout = envelope["stdout"]?.stringValue { payload = jsonObject(stdout) }
        if payload == nil {
            let texts = result.content.compactMap { $0.objectValue?["text"]?.stringValue }
            payload = texts.lazy.compactMap(jsonObject).first
        }
        if payload == nil, !envelope.isEmpty, envelope["succeeded"] == nil { payload = envelope }
        let exitCode = envelope["exitCode"]?.intValue ?? 0
        let failed =
            result.isError || envelope["succeeded"]?.boolValue == false || exitCode != 0
            || payload?["status"]?.stringValue == "error" || payload?["ok"]?.boolValue == false
        if failed { throw NotesFolderDeleteError(message: engineMessage(result, payload: payload)) }
        guard let payload else { throw NotesFolderDeleteError(message: "The engine's answer had no receipt.") }
        return payload
    }

    /// The first value under `key` in a receipt, looking a few objects deep.
    static func receiptValue(_ key: String, in value: Value, depth: Int = 0) -> Value? {
        guard depth < 4, let object = value.objectValue else { return nil }
        if let found = object[key] { return found }
        for nestedKey in object.keys.sorted() {
            if let nested = object[nestedKey], let found = receiptValue(key, in: nested, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func jsonObject(_ text: String) -> [String: Value]? {
        try? JSONDecoder().decode([String: Value].self, from: Data(text.utf8))
    }

    private static func engineText(_ result: EngineResult) -> String {
        let envelope = result.structuredContent?.objectValue ?? [:]
        let streams = [envelope["stdout"], envelope["stderr"], envelope["error"]].compactMap { $0?.stringValue }
        let blocks = result.content.compactMap { $0.objectValue?["text"]?.stringValue }
        return (streams + blocks).joined(separator: "\n")
    }

    private static func engineMessage(_ result: EngineResult, payload: [String: Value]?) -> String {
        let envelope = result.structuredContent?.objectValue ?? [:]
        let candidates = [payload?["message"], payload?["error"], envelope["error"], envelope["stderr"]]
        if let message = candidates.compactMap({ $0?.stringValue }).first(where: { !$0.isEmpty }) { return message }
        let text = engineText(result)
        return text.isEmpty ? "The engine refused the change." : text
    }

    private static func trashedSummary(_ trashed: [Value]) -> String {
        guard !trashed.isEmpty else { return "No note was moved to Recently Deleted." }
        let lines = trashed.compactMap(\.objectValue).map { note -> String in
            let name = note["name"]?.stringValue ?? ""
            let id = (note["identifier"] ?? note["scriptIdentifier"])?.stringValue ?? ""
            let backup = note["attachmentBackup"]?.stringValue.map { ", attachment backup \($0)" } ?? ""
            return "\"\(name)\" (\(id)\(backup))"
        }
        return "Moved to Recently Deleted before this: \(lines.joined(separator: "; "))."
    }
}
