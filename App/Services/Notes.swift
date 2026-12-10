import AppKit
import OSLog
import PDFKit
import TopoText

private let log = Logger.service("notes")
private let notesContainerURL = TopoText.Store.defaultRoot

/// How long one read of the Notes database may run, set deliberately rather than inherited.
///
/// TopoText 0.4.1 applies the limit to each operation, a whole snapshot included, and an operation
/// holds a read transaction that can delay Notes' own WAL checkpoints, so the limit should be short.
/// TopoText's default, 10 seconds, is the right value, so it is written out here to keep a later
/// TopoText default from changing it unnoticed. A search is bounded by iMCP's own scan budget
/// (`metadataScanLimit`, 2,000 notes, and `contentReadLimit`, 500 note bodies decoded), which should fit
/// inside 10 seconds on a large store (reasoned, not measured). A longer limit would only keep the transaction
/// open longer. A read that hits the limit throws `timedOut`, which `StoreError` words as a retryable error.
private let notesStoreConfiguration =
    (try? TopoText.Store.Configuration(timeLimit: .seconds(10))) ?? .default
private let notesDatabaseName = "NoteStore.sqlite"
private let notesDatabasePath = notesContainerURL.appendingPathComponent(notesDatabaseName).path
private let notesContainerBookmarkKey: String = "me.mattt.iMCP.notesContainerBookmark"

/// Lets a closure that must be `Sendable` hold the Notes service, which guards its own state.
struct UncheckedServiceBox: @unchecked Sendable {
    let service: NotesService
}

/// Reads notes from the database that the Notes app keeps on this Mac.
///
/// Apple provides no public API for Notes,
/// so this service reads the app's database with TopoText, which never writes to it.
final class NotesService: NSObject, Service, NSOpenSavePanelDelegate {
    static let shared = NotesService()

    /// The Notes folder to read when one is given, instead of the bookmarked or default folder.
    ///
    /// Only tests pass one, pointing the service at a synthetic store, as
    /// `MailService(mailDirectoryURL:)` does for Mail. The live service passes
    /// nothing and keeps the bookmark-then-default resolution below.
    private let notesDirectoryOverride: URL?

    init(notesDirectoryOverride: URL? = nil) {
        self.notesDirectoryOverride = notesDirectoryOverride
        super.init()
    }

    func activate() async throws {
        log.debug("Starting notes service activation")
        try await requestDatabaseAccess()
        log.debug("Successfully activated notes service")
    }

    var isActivated: Bool {
        get async {
            var isActivated = canAccessDatabaseAtDefaultPath
            // Only probe the bookmark when one exists, so polling a Mac that has
            // not granted access yet does not log an error every time.
            if UserDefaults.standard.data(forKey: notesContainerBookmarkKey) != nil {
                isActivated = isActivated || canAccessDatabaseUsingBookmark
            }
            log.debug("Notes service activation status: \(isActivated)")
            return isActivated
        }
    }

    /// The tools that read notes. `tools` adds the ones that change the Notes app (see `NotesWrite.swift`).
    @ToolBuilder var readTools: [Tool] {
        Tool(
            name: "notes_folders",
            description:
                "List every folder in the Notes app, nested ones included, with each folder's path (such as Personal/Tattoos), account, and how many notes it holds. Any tool that takes a folder accepts its plain name when only one folder has it, its path, or its name without leading emoji. Folders that were deleted and are kept in Recently Deleted are left out unless includeRecentlyDeleted is true.",
            inputSchema: .object(
                properties: [
                    "includeRecentlyDeleted": .boolean(
                        description: "Also list folders that were deleted and are kept in Recently Deleted",
                        default: false
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Folders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try self.checkDatabaseAccess()
            let includesDeleted = try self.argument("includeRecentlyDeleted", in: arguments, as: \.boolValue) ?? false
            let all = try await self.withStore { try await $0.folders() }
            let nodes = all.map {
                FolderNode(
                    id: $0.id,
                    name: $0.name,
                    parentID: $0.parentID,
                    accountName: $0.account?.name,
                    isRecentlyDeleted: $0.isRecentlyDeleted
                )
            }
            let hidden = includesDeleted ? [] : foldersInRecentlyDeleted(nodes)
            let folders = all.filter { !hidden.contains($0.id) }

            let list: Value = [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "name": "Note Folders",
                "numberOfItems": .int(folders.count),
                "itemListElement": Value.array(folders.map { $0.value(in: folders) }),
            ]
            return await self.withScriptIdentifiers(list)
        }

        Tool(
            name: "notes_fetch",
            description:
                "Fetch notes from the Notes app, most recently edited first, with each note's title, preview, folder, dates, tags (keywords), and the notes it links to (linkedNotes). Tags and links are database records, which may remain after their text is deleted; links set on ordinary text are not listed. Locked and Recently Deleted notes supply no tags or links but can be link targets. Filter by text, folder, account, edit or creation dates, tags, pinned, locked, shared, or Quick Note state, word counts, and what a note contains (checklists, tables, links, attachments). With a query, each note has matchedIn: the parts of the note that contain the query, from title, text (the body, including tags, tables, and link cards), imageText (text Notes recognized in images or scans), and handwriting (text Notes recognized in handwriting in drawings). It is empty when none of them contains the query alone, for instance when only the preview or text spanning two parts matched; it is omitted for a note whose contents could not be read unless its title matched. With structuredQuery instead of query, a Boolean query in the Notes engine's syntax selects the notes: title:, body:, text:, folder:, account:, tag:, has: facets, checklist:done/open, pinned/locked/shared/quicknote, words: comparisons, and created:/modified: date comparisons, combined with AND, OR, NOT, -, parentheses, and quoted phrases; the other filters cannot be combined with it, and folder and account still scope it. Use notes_read for a note's full contents. Notes in Recently Deleted are left out unless that folder is requested or includeRecentlyDeleted is true. To list every note locked with a password, including locked notes in Recently Deleted, pass locked: true with includeRecentlyDeleted: true; locked notes with no folder (abandoned drafts) are listed from the database too, with no isPartOf, when no folder or account scopes the fetch. An unscoped fetch with includeRecentlyDeleted also lists, after the page, the tombstoned notes marked for deletion and pending permanent deletion (marked tombstoned), as the Notes engine's trash --all listed them. When more notes may match, the result has a nextCursor; pass it as cursor, with the same filters, to continue.",
            inputSchema: .object(
                properties: [
                    "query": .string(
                        description:
                            "Text to search for in note titles and contents, including tags, tables, and text recognized in images (case-insensitive)"
                    ),
                    "folder": .string(
                        description:
                            "Name, path (Parent/Child), or @id of a folder, as returned by notes_folders, or its x-coredata:// scriptIdentifier. A name works at any depth and without its leading emoji when only one folder matches. Fetches only the notes directly in that folder"
                    ),
                    "start": .string(
                        description:
                            "Start of the range of dates the notes were last edited (inclusive). If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End of the range of dates the notes were last edited (exclusive). If timezone is omitted, local time is assumed. A date-only value includes that whole day.",
                        format: .dateTime
                    ),
                    "tag": .array(
                        description:
                            "Tags the notes must all have, with or without the leading #, as in [\"groceries\"] (case-insensitive). Reads the contents of each candidate note",
                        items: .string()
                    ),
                    "has": .array(
                        description:
                            "What the notes must all contain. attachment is any image, table, drawing, file, or link card; link is a link in the text or a link card; scan is a scanned document. Reads the contents of each candidate note",
                        items: .string(enum: NoteFeature.allCases.map { .string($0.rawValue) })
                    ),
                    "pinned": .boolean(
                        description: "Only pinned notes when true, only notes that are not pinned when false"
                    ),
                    "locked": .boolean(
                        description:
                            "Only notes locked with a password when true, only notes that are not locked when false"
                    ),
                    "shared": .boolean(
                        description:
                            "Only shared notes when true (a note shared itself or in a shared folder), only notes that are not shared when false"
                    ),
                    "quickNote": .boolean(
                        description:
                            "Only Quick Notes when true (notes Notes flags as made with Quick Note), only notes that are not Quick Notes when false. Drafts that have no folder are not notes any tool lists, so they never match"
                    ),
                    "minWords": .integer(
                        description: "Fewest words in a note's contents. Reads the contents of each candidate note",
                        minimum: 0
                    ),
                    "maxWords": .integer(
                        description: "Most words in a note's contents. Reads the contents of each candidate note",
                        minimum: 0
                    ),
                    "createdStart": .string(
                        description:
                            "Start of the range of dates the notes were created (inclusive). If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "createdEnd": .string(
                        description:
                            "End of the range of dates the notes were created (exclusive). If timezone is omitted, local time is assumed. A date-only value includes that whole day.",
                        format: .dateTime
                    ),
                    "includeRecentlyDeleted": .boolean(
                        description:
                            "Include notes in Recently Deleted when no folder is given. Ignored when folder is set",
                        default: false
                    ),
                    "limit": .integer(
                        description: "Maximum notes to return",
                        default: .int(TopoText.Note.FetchRequest.defaultLimit),
                        minimum: 1,
                        maximum: TopoText.Note.FetchRequest.maximumLimit
                    ),
                    "cursor": .string(
                        description: "The nextCursor of a previous result, to fetch the notes after it"
                    ),
                    "structuredQuery": .string(
                        description:
                            "A Boolean query in the Notes engine's syntax, used instead of query: fields title:, body:, text:, folder:, account:, tag:, has: (link, attachment, checklist, drawing, image, video, audio, pdf, url, scan, map, table), checklist:done/open, pinned/locked/shared/quicknote, words: and created:/modified: comparisons, with AND, OR, NOT, -, parentheses, and \"quoted phrases\""
                    ),
                    "scanLimit": .integer(
                        description:
                            "The most candidate notes one call examines before giving up (default 2000, or 5000 with structuredQuery)",
                        minimum: 1,
                        maximum: 10_000
                    ),
                    "account": .string(
                        description:
                            "Only notes in folders of this account, by the name or @id notes_accounts returns"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Notes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            log.debug("Starting notes fetch with arguments: \(arguments)")

            var request = TopoText.Note.FetchRequest()
            request.query = try self.argument("query", in: arguments, as: \.stringValue)
            let structuredText = try self.argument("structuredQuery", in: arguments, as: \.stringValue)
            let scanLimitArgument = try self.argument("scanLimit", in: arguments, as: \.intValue)
            if let scanLimitArgument, !(1 ... 10_000).contains(scanLimitArgument) {
                throw ArgumentError.invalid("scanLimit must be between 1 and 10000")
            }
            let accountArgument = try self.argument("account", in: arguments, as: \.stringValue)
            if let limit = try self.argument("limit", in: arguments, as: \.intValue) {
                request.limit = limit
            }
            request.startDate = try self.dateArgument("start", in: arguments, isEnd: false)
            request.endDate = try self.dateArgument("end", in: arguments, isEnd: true)
            request.includesRecentlyDeleted =
                try self.argument("includeRecentlyDeleted", in: arguments, as: \.boolValue) ?? false
            if let cursor = try self.argument("cursor", in: arguments, as: \.stringValue) {
                guard let cursor = TopoText.Note.FetchRequest.Cursor(cursor) else {
                    throw ArgumentError.invalid("cursor must be the nextCursor of a previous result")
                }
                request.cursor = cursor
            }
            let givenFolder = try self.argument("folder", in: arguments, as: \.stringValue)
            let folderArgument: String?
            if let givenFolder {
                folderArgument = try await self.resolvedFolderArgument(givenFolder)
            } else {
                folderArgument = nil
            }
            var filter = try self.noteFilter(from: arguments)

            try self.checkDatabaseAccess()
            if filter.isShared != nil {
                filter.sharedNoteIDs = try await self.sharedNoteUUIDs()
            }
            if filter.isQuickNote != nil {
                filter.quickNoteIDs = try await self.quickNoteUUIDs()
            }
            let noteFilter = filter
            let baseRequest = request
            if let structuredText {
                if request.query != nil {
                    throw ArgumentError.invalid("Pass either query or structuredQuery, not both")
                }
                guard filter.isEmpty, request.startDate == nil, request.endDate == nil, request.cursor == nil
                else {
                    throw ArgumentError.invalid(
                        "structuredQuery can't be combined with the other notes_fetch filters; "
                            + "put every condition in the query, with folder and account as their own arguments"
                    )
                }
                let parsedQuery: BooleanNoteQuery
                do {
                    parsedQuery = try parseBooleanNoteQuery(structuredText)
                } catch let error as NotesSearchQueryError {
                    throw ArgumentError.invalid(error.message)
                }
                return try await self.structuredFetchResult(
                    query: parsedQuery,
                    limit: request.limit,
                    scanLimit: scanLimitArgument ?? 5000,
                    folderArgument: folderArgument,
                    accountArgument: accountArgument,
                    includesRecentlyDeleted: request.includesRecentlyDeleted
                )
            }
            let metadataScanLimit = scanLimitArgument ?? Self.metadataScanLimit
            let (page, folders, tags, links, matches) = try await self.withStore { store in
                // The folders and the notes come from one snapshot, so they agree.
                try await store.withSnapshot { snapshot in
                    let folders = try snapshot.folders()
                    var request = baseRequest
                    if folderArgument != nil || accountArgument != nil {
                        request.folderIDs = try Self.scopedFolderIDs(
                            folderArgument: folderArgument,
                            accountArgument: accountArgument,
                            in: folders
                        )
                    }
                    let page = try searchNotes(
                        request,
                        filter: noteFilter,
                        scanLimit: metadataScanLimit,
                        contentReadLimit: Self.contentReadLimit,
                        in: SnapshotNoteSource(snapshot: snapshot)
                    )
                    // Tags and links come from the database's rows, so they cost no decoding.
                    // A database that can't supply them still gives the page without them.
                    let ids = page.notes.map(\.id)
                    let tags = try readIfSupported { try snapshot.tags(for: ids) } ?? [:]
                    let links = try readIfSupported { try snapshot.links(from: ids) } ?? [:]
                    // Where the query matched is worked out for the returned notes only. The contents
                    // the filters already read are reused; the rest are read here, one note at a time.
                    var matches: [TopoText.Note.ID: [NoteMatchField]] = [:]
                    var unchecked = 0
                    // Trimmed as TopoText trims the query it searches with.
                    if let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines),
                        !query.isEmpty
                    {
                        for note in page.notes {
                            var content = page.contents[note.id]
                            if content == nil, !note.isLocked {
                                content = try? snapshot.content(for: note.id)
                            }
                            if content == nil { unchecked += 1 }
                            let fields = noteMatchFields(query: query, title: note.title, content: content)
                            // Without contents, only a title match is known; otherwise say nothing.
                            if content != nil || !fields.isEmpty { matches[note.id] = fields }
                        }
                    }
                    return (page, folders, tags, links, NoteMatches(fields: matches, uncheckedCount: unchecked))
                }
            }
            let result = page
            if !result.unreadableNoteIDs.isEmpty {
                log.warning(
                    "Matched \(result.unreadableNoteIDs.count) notes by title and preview alone, because their contents could not be read"
                )
            }

            log.debug("Successfully fetched \(result.notes.count) notes")
            // A locked-only fetch with no folder/account scope also lists the locked notes
            // that have no folder (abandoned drafts), from the database's rows: no listing
            // reaches them, and finding them is the point of asking what is locked. A
            // database that can't supply them still gives the page without them.
            var folderlessRows: [[String: Value]] = []
            if filter.isLocked == true, folderArgument == nil, accountArgument == nil, request.query == nil {
                let known = Set(page.notes.map { $0.id.description.uppercased() })
                let folderless = (try? await self.lockedFolderlessNotes()) ?? []
                folderlessRows =
                    folderless
                    .filter { !known.contains($0.identifier.uppercased()) }
                    .map(Self.folderlessLockedProperties)
            }
            // An unscoped fetch that includes Recently Deleted also lists the tombstoned
            // notes (marked for deletion, hidden in Notes.app), from the database's rows:
            // the engine's `trash --all` and `notes --include-deleted` list them, and no
            // listing reaches them. A locked-only fetch lists only the locked ones.
            var tombstonedRows: [[String: Value]] = []
            if request.includesRecentlyDeleted, folderArgument == nil, accountArgument == nil,
                request.query == nil, filter.isEmpty || filter.isLocked == true
            {
                let known = Set(page.notes.map { $0.id.description.uppercased() })
                    .union(folderlessRows.compactMap { $0["@id"]?.stringValue?.uppercased() })
                let tombstoned = (try? await self.tombstonedNotes()) ?? []
                tombstonedRows =
                    tombstoned
                    .filter { !known.contains($0.identifier.uppercased()) }
                    .filter { filter.isLocked != true || $0.isLocked }
                    .map(Self.tombstonedProperties)
            }
            let elements: [Value] =
                page.notes.map { note in
                    var object = note.properties(in: folders, tags: tags, links: links)
                    object.merge(page.traits[note.id]?.properties ?? [:]) { current, _ in current }
                    if let fields = matches.fields[note.id] {
                        object["matchedIn"] = .array(fields.map { .string($0.rawValue) })
                    }
                    return Value.object(object)
                } + folderlessRows.map { Value.object($0) } + tombstonedRows.map { Value.object($0) }
            var list: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "name": "Notes",
                "numberOfItems": .int(elements.count),
                "itemListElement": .array(elements),
            ]
            if let nextCursor = result.nextCursor {
                list["nextCursor"] = .string(nextCursor.description)
            }
            // Without this, a search that skipped some contents looks complete.
            var caveats: [String] = []
            if !result.unreadableNoteIDs.isEmpty {
                list["unreadableNoteIDs"] = .array(result.unreadableNoteIDs.map { .string($0.description) })
                caveats.append(
                    filter.needsContents
                        ? "The contents of the notes in unreadableNoteIDs could not be read, so they were left out of the results because the filters need a note's contents."
                        : "The contents of the notes in unreadableNoteIDs could not be read, so the search matched them by title and preview alone. These notes can contain the query without appearing in the results."
                )
            }
            if matches.uncheckedCount > 0 {
                caveats.append(
                    "The contents of \(matches.uncheckedCount) returned notes could not be read to place the match, so matchedIn is omitted for them unless their title matched."
                )
            }
            if let stoppedEarly = page.stoppedEarly {
                switch stoppedEarly {
                case .contentRead:
                    caveats.append(
                        "The search read the contents of \(Self.contentReadLimit) notes without filling the page, so more notes can match. Pass nextCursor as cursor to continue."
                    )
                case .metadataScan:
                    caveats.append(
                        "The search scanned \(Self.metadataScanLimit) notes without filling the page, so more notes can match. Pass nextCursor as cursor to continue."
                    )
                }
            }
            if !folderlessRows.isEmpty {
                caveats.append(
                    "\(folderlessRows.count) locked notes with no folder were listed from the database after the page; they have no folder to open."
                )
            }
            if !tombstonedRows.isEmpty {
                caveats.append(
                    "\(tombstonedRows.count) tombstoned notes (marked for deletion, pending permanent deletion) were listed from the database after the page, marked tombstoned."
                )
            }
            if !caveats.isEmpty {
                list["description"] = .string(caveats.joined(separator: " "))
            }
            return await self.withScriptIdentifiers(.object(list))
        }

        Tool(
            name: "notes_smart_folders",
            description:
                "List the smart folders in the Notes app, with the rules that select their notes. Smart folders collect notes by a query and hold none of their own, so notes_folders leaves them out. rules is the stored query with single-clause and clauses unwrapped and its Recently Deleted filter removed; anything else, such as or clauses, is as stored, and conflicting filters leave rules as stored. includesRecentlyDeleted appears only when true. query is the stored text.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Smart Folders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            await self.withScriptIdentifiers(try await self.smartFoldersResult())
        }

        Tool(
            name: "notes_tags",
            description:
                "List the tags (#hashtags) used in the Notes app, with how many notes carry each one, most used first. Counts come from database records, which may remain after a tag's text is deleted. Locked notes are skipped, and notes in Recently Deleted unless includeRecentlyDeleted is true.",
            inputSchema: .object(
                properties: [
                    "includeRecentlyDeleted": .boolean(
                        description: "Whether notes in Recently Deleted count",
                        default: false
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Tags",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.tagsResult(arguments)
        }

        Tool(
            name: "notes_read",
            description:
                "Read the full contents of a note from the Notes app (by its UUID or x-coredata:// id), as Markdown with headings, lists, checklists, links, and tables, or as plain text, with its tags (keywords), the notes it links to (linkedNotes), the notes that link to it (linkedFrom), and its word count. Tags and links are database records, which may remain after their text is deleted; links set on ordinary text are not listed. Locked and Recently Deleted notes supply no tags or links but can be link targets. Attachments such as images and drawings appear as bracketed descriptions; notes_attachments lists them. When Notes has recognized text in an image or scan, imageText lists it per attachment as recognizedText (found by Notes reading the picture, not written in the note; it can be wrong, and a long one is cut, with recognizedTextTruncated). Handwriting Notes recognized in a drawing is listed the same way, as handwritingText (with handwritingTextTruncated). With format blocks, the result carries the note's paragraphs as typed blocks (style, text, runs with formatting and attachment identifiers, checklist items stamped with their index) beside its markdown, the way the Notes engine's notes_show answers. Notes locked with a password can't be read.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "format": .string(
                        description:
                            "Format of the returned text, or blocks for the note's paragraphs as typed blocks instead of text",
                        default: .string("markdown"),
                        enum: ["markdown", "plain", "blocks"]
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Note",
                readOnlyHint: true,
                openWorldHint: false
            ),
            meta: AppWidget.view.toolMeta(kind: "note")
        ) { arguments in
            let id = try await self.noteID(from: arguments)
            let format = try self.argument("format", in: arguments, as: \.stringValue) ?? "markdown"
            guard ["markdown", "plain", "blocks"].contains(format) else {
                throw ArgumentError.invalid("format must be one of: markdown, plain, blocks")
            }

            try self.checkDatabaseAccess()
            let context = try await self.readContext(for: id)
            let (note, content) = (context.note, context.content)

            var object = note.properties(in: context.folders)
            object["@context"] = "https://schema.org"
            object["@type"] = "NoteDigitalDocument"
            object["encodingFormat"] = .string(
                format == "blocks" ? "application/json" : format == "plain" ? "text/plain" : "text/markdown"
            )
            if format == "blocks" {
                // The engine's notes_show answer, from the same decoded body: typed blocks
                // beside the markdown, with checklist totals and the folder identifier.
                object["blocks"] = .array(
                    noteBlocks(in: content, identifier: id.description, folderIdentifier: note.folderID?.description)
                )
                object["markdown"] = .string(content.markdown())
                object["identifier"] = .string(id.description)
                if let folderID = note.folderID {
                    object["folderIdentifier"] = .string(folderID.description)
                }
                let counts = checklistCounts(in: content)
                object["checklistTotal"] = .int(counts.total)
                object["checklistDone"] = .int(counts.done)
            } else {
                object["text"] = .string(format == "plain" ? content.plainText() : content.markdown())
            }
            object.merge(context.inlineProperties) { current, _ in current }
            object.merge(NoteTraits(content: content).properties) { current, _ in current }
            let imageText = imageTextValues(in: content)
            if !imageText.isEmpty {
                object["imageText"] = .array(imageText)
            }
            return await self.withScriptIdentifiers(.object(object))
        }

        Tool(
            name: "notes_attachments",
            description:
                "List the attachments of a note in the Notes app, such as images, drawings, tables, PDFs, and link cards, with each one's name, kind, type, and size in bytes. Returns what Notes records about them, not the files' contents, except that an image or scan with text Notes recognized in it has that text as recognizedText (not note text; it can be wrong, and a long one is cut, with recognizedTextTruncated), and a drawing with handwriting Notes recognized has it as handwritingText (the same caveats, cut with handwritingTextTruncated). With firstImage, only the note's lead visual is listed: the first image in body order, or when there is none the first scan or drawing, or no attachments when the note holds none. Notes locked with a password can't be read.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "firstImage": .boolean(
                        description:
                            "List only the note's lead visual (first image in body order, else first scan or drawing)",
                        default: false
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Attachments",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let firstImage = try self.argument("firstImage", in: arguments, as: \.boolValue) ?? false
            return try await self.attachmentsResult(arguments, firstImage: firstImage)
        }

        Tool(
            name: "notes_deep_link",
            description:
                "Get the applenotes:// deep link that opens one note in the Notes app, without launching Notes, with the note's identifier and title. This is iMCP+'s own answer to the Notes engine's notes_open_link tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "note_id": .string(
                        description:
                            "The note's id, under the spelling the Notes engine's notes_open_link took; the same values id takes"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Note Deep Link",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try await self.noteID(from: arguments)
            try self.checkDatabaseAccess()
            let title = try await self.withStore { store in
                try await store.withSnapshot { try $0.note(for: id).title }
            }
            return noteDeepLinkValue(identifier: id.description, title: title)
        }

        tablesTool

        linksTool

        transcribeAudioTool

        fetchImageTool

        attachmentBytesTool

        Tool(
            name: "notes_recent_changes",
            description:
                "List notes by when they changed, for bringing a collection up to date. By default, notes newest first. With since (an ISO date, or a modifiedCheckpoint from a prior result), only notes changed strictly after it, newest first. With changedAfter, oldest first strictly after the bound: start for the beginning, a prior result's changeCursor to page (every row in those results carries one), or a modifiedCheckpoint or ISO date. Each result carries modifiedCheckpoint. Notes in Recently Deleted are left out. This is iMCP+'s own answer to the Notes engine's notes_recent tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "limit": .integer(
                        description: "Maximum notes to return",
                        default: .int(25),
                        minimum: 1,
                        maximum: 10_000
                    ),
                    "folder": .string(
                        description:
                            "Only notes directly in this folder: its name, its path (Parent/Child), its @id as returned by notes_folders, or its x-coredata:// scriptIdentifier"
                    ),
                    "account": .string(
                        description:
                            "Only notes in folders of this account, by the name or @id notes_accounts returns"
                    ),
                    "since": .string(
                        description:
                            "ISO date/datetime, or the exact modifiedCheckpoint of a prior row. Newest first; not a page cursor."
                    ),
                    "changedAfter": .string(
                        description:
                            "start, or the changeCursor of the last row of the previous page. Oldest first."
                    ),
                    "changed_after": .string(
                        description: "The same bound as changedAfter, under the spelling the Notes engine took."
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Recent Changes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.recentChangesResult(arguments)
        }

        Tool(
            name: "notes_accounts",
            description:
                "List the accounts in the Notes app, such as iCloud and On My Mac, with how many folders and notes each holds. Notes in Recently Deleted are counted apart.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Accounts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.accountsResult()
        }

        Tool(
            name: "notes_stats",
            description:
                "Summarize the notes in the Notes app: how many there are in total, by account, pinned, locked, and in Recently Deleted, and when the oldest and newest were last edited. Reads note metadata only, so it is quick. With sync: true it also adds syncStatus: per account, how many notes wait to upload to iCloud (uploadPending, from the note's own change or an attachment) as Notes holds it on this Mac, read only and never forcing a sync, with the engine sync-status fields (state, pendingUpload, unclassifiedCloudStates, secondsSinceLocalChange, recentLocalActivity, warnings) over the same totals. That part needs Private Notes features and reads every note, so it is slower; without them syncStatus says it is unavailable.",
            inputSchema: .object(
                properties: [
                    "sync": .boolean(
                        description: "Also report, per account, how many notes wait to upload",
                        default: false
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Summarize Notes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let sync = try self.argument("sync", in: arguments, as: \.boolValue) ?? false
            return try await self.statisticsResult(includingSync: sync)
        }
    }

    /// The `notes_list_tables` tool, kept out of the `readTools` builder above.
    private var tablesTool: Tool {
        Tool(
            name: "notes_list_tables",
            description:
                "Decode the native table attachments in one note as rows of cell text, in body order, each with its identifier and its row and column counts. A table whose cells can't be decoded is left out. This is iMCP+'s own answer to the Notes engine's notes_decode_tables tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "note_id": .string(
                        description:
                            "The note's id, under the spelling the Notes engine's notes_decode_tables took; the same values id takes"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Tables",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try await self.noteID(from: arguments)
            try self.checkDatabaseAccess()
            let tables = try await self.withStore { store in
                try await store.withSnapshot { snapshot in
                    noteTableValues(in: try snapshot.content(for: id))
                }
            }
            let result: [String: Value] = [
                "@context": .string("https://schema.org"),
                "@type": .string("ItemList"),
                "name": .string("Note Tables"),
                "url": .string(noteURL(for: id)),
                "numberOfItems": .int(tables.count),
                "itemListElement": .array(tables),
            ]
            return Value.object(result)
        }
    }

    /// The `notes_list_links` tool, kept out of the `readTools` builder above.
    private var linksTool: Tool {
        Tool(
            name: "notes_list_links",
            description:
                "List the links in notes: inline text links (kind inline), link cards (kind card, with their attachmentIdentifier), and native note and section links (kind note or section, with targetNote and, for a section, paragraphId). With id, the links in that one note, inline links included. With folder or account, or neither for every note, the links across those notes newest first; inline links are included only with includeInline, because scanning every body is slower. Each link names the note it was found in (noteIdentifier, noteTitle). This is iMCP+'s own answer to the Notes engine's notes_links tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier, to list only that note's links"
                    ),
                    "note_id": .string(
                        description:
                            "The note's id, under the spelling the Notes engine's notes_links took; the same values id takes"
                    ),
                    "folder": .string(
                        description:
                            "Only notes directly in this folder: its name, its path (Parent/Child), its @id as returned by notes_folders, or its x-coredata:// scriptIdentifier"
                    ),
                    "account": .string(
                        description:
                            "Only notes in folders of this account, by the name or @id notes_accounts returns"
                    ),
                    "includeInline": .boolean(
                        description:
                            "Also scan note bodies for inline text links when listing a folder, an account, or every note",
                        default: false
                    ),
                    "include_inline": .boolean(
                        description: "The same switch, under the spelling the Notes engine took.",
                        default: false
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Note Links",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.linkListResult(arguments)
        }
    }

    /// The `notes_transcribe_audio` tool, kept out of the `readTools` builder above.
    ///
    /// A separate tool from `notes_stored_transcript`, not a mode of it: the stored read goes through the
    /// NotesShared bridge and runs no recognition, while this one needs each recording's file (TopoText)
    /// and the Speech Recognition grant, and refuses precisely — without prompting — when that grant is
    /// missing. This is iMCP+'s own answer to the live form of the Notes engine's notes_transcribe tool,
    /// which it replaces; the stored form it replaces is `notes_stored_transcript`.
    private var transcribeAudioTool: Tool {
        Tool(
            name: "notes_transcribe_audio",
            description:
                "Transcribe a note's audio attachments (voice recordings and audio files) with speech recognition on this Mac, one result per recording in body order: transcript, locale, and duration in seconds when known. Pass attachmentIdentifier to transcribe one recording only. locale is a language tag such as en-US (default) or it-IT. Recognition runs offline with SpeechAnalyzer on macOS 26 or later (SFSpeechRecognizer before it), and may download that locale's speech model once. It needs the Speech Recognition grant for iMCP+: when it has not been granted, the call refuses with where to grant it and never prompts during the call. For the transcript Notes already stored for a recording, which needs no grant and runs no recognition, use notes_stored_transcript. A recording whose file is not on this Mac, or that cannot be transcribed, is reported per recording (status error with a code) beside the ones that succeed. Locked notes can't be read.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "note_id": .string(
                        description:
                            "The note's id, under the spelling the Notes engine's notes_transcribe took; the same values id takes"
                    ),
                    "attachmentIdentifier": .string(
                        description:
                            "The identifier of one audio attachment to transcribe, as notes_attachments lists it; left out, every audio attachment in the note is transcribed"
                    ),
                    "locale": .string(
                        description: "Language to transcribe in, as a language tag such as en-US (default) or it-IT",
                        default: .string(NotesTranscription.defaultLocale)
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Transcribe Note Audio",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try await self.noteID(from: arguments)
            let localeArgument = try self.argument("locale", in: arguments, as: \.stringValue)
            let locale: String
            do {
                locale = try NotesTranscription.validatedLocale(localeArgument)
            } catch let failure as NotesTranscription.Failure {
                throw ArgumentError.invalid(failure.message)
            }
            let attachmentText = try self.argument("attachmentIdentifier", in: arguments, as: \.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let wanted: String?
            if let attachmentText, !attachmentText.isEmpty {
                if let parsed = NotesScriptID(attachmentText), parsed.kind == .attachment,
                    let uuid = try await self.idMapper.uuids(forScriptIDs: [attachmentText])[attachmentText]
                {
                    wanted = uuid
                } else {
                    wanted = attachmentText
                }
            } else {
                wanted = nil
            }
            // The grant is read, never asked for: a tool call must not prompt modally.
            if let refusal = NotesTranscription.authorizationFailure(NotesTranscription.liveAuthorization()) {
                throw ArgumentError.invalid(refusal.message)
            }
            try self.checkDatabaseAccess()
            // The snapshot closes before any recognition runs: files are gathered here, and transcribed
            // afterwards, so no read transaction is held open for the length of a recording.
            let inputs = try await self.withStore { store in
                try await store.withSnapshot { snapshot -> [NotesTranscription.AttachmentInput] in
                    let content = try snapshot.content(for: id)
                    var seen: Set<TopoText.Note.Attachment.ID> = []
                    var found: [NotesTranscription.AttachmentInput] = []
                    for paragraph in content.paragraphs {
                        for attachment in paragraph.runs.compactMap(\.attachment)
                        where attachment.kind == .audio && seen.insert(attachment.id).inserted {
                            if let wanted,
                                attachment.id.description.caseInsensitiveCompare(wanted) != .orderedSame
                            {
                                continue
                            }
                            found.append(
                                NotesTranscription.AttachmentInput(
                                    identifier: attachment.id.description,
                                    fileURL: try? snapshot.fileURL(for: attachment.id)
                                )
                            )
                        }
                    }
                    return found
                }
            }
            if inputs.isEmpty {
                throw ArgumentError.invalid(
                    wanted == nil
                        ? "No voice recordings found in this note."
                        : "No audio attachment has the id \(attachmentText ?? ""); use notes_attachments to list them"
                )
            }
            let results = await NotesTranscription.transcribeAll(
                inputs,
                locale: locale,
                transcriber: LiveNotesTranscriber()
            )
            return Value.object([
                "identifier": .string(id.description),
                "status": .string(NotesTranscription.overallStatus(results)),
                "locale": .string(locale),
                "transcripts": .array(results.map(\.value)),
            ])
        }
    }

    /// The `notes_attachment_image` tool, kept out of the `readTools` builder above.
    private var fetchImageTool: Tool {
        Tool(
            name: "notes_attachment_image",
            description:
                "Return one image attached to a note as image content, without writing any file. Get the attachment identifier from notes_attachments. By default the image is scaled down so its long edge is at most maxDimension pixels (2048) and sent as JPEG or PNG, so full-size camera photos and large screenshots work (originals up to 25 MiB); the structured result gives the original and returned sizes and the returned data's sha256. Pass original=true for the original bytes unchanged (at most 8 MiB; save larger ones to a file with notes_save_attachment). Refuses an attachment that isn't an image, a locked note, and an original that isn't downloaded to this Mac. A scanned document returns one page (page, 1 by default) drawn as an image; original=true returns its PDF as a resource (at most 8 MiB). This is iMCP+'s own answer to the Notes engine's notes_fetch_image tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "note_uuid": .string(
                        description:
                            "The note's UUID, under the spelling the Notes engine's notes_fetch_image took; the same value id takes"
                    ),
                    "attachmentId": .string(
                        description:
                            "The attachment's @id from notes_attachments, or its x-coredata:// id from notes_list_attachments"
                    ),
                    "attachmentIdentifier": .string(
                        description:
                            "The attachment's identifier, under the spelling the Notes engine's notes_fetch_image took"
                    ),
                    "attachment_identifier": .string(
                        description:
                            "The attachment's identifier, under the spelling the Notes engine's notes_fetch_image took."
                    ),
                    "maxDimension": .integer(
                        description:
                            "Longest edge of the returned image in pixels; a larger image is scaled down to it. Ignored with original=true",
                        default: .int(2048),
                        minimum: 64,
                        maximum: 8192
                    ),
                    "max_dimension": .integer(
                        description: "The same limit as maxDimension, under the spelling the Notes engine took."
                    ),
                    "original": .boolean(
                        description:
                            "Return the original bytes unchanged instead of a scaled copy; refused above maxBytes",
                        default: false
                    ),
                    "page": .integer(
                        description:
                            "For a scanned PDF, which page to draw as the image (1 is the first); the result gives pageCount",
                        default: .int(1),
                        minimum: 1,
                        maximum: 1000
                    ),
                    "maxBytes": .integer(
                        description:
                            "Refuse an original larger than this. At most 25 MiB, which is the default for a scaled copy; with original=true the default is 8 MiB and the most is 8 MiB",
                        minimum: 1,
                        maximum: 25_000_000
                    ),
                    "max_bytes": .integer(
                        description: "The same limit as maxBytes, under the spelling the Notes engine took."
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Note Attachment Image",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.fetchAttachmentImageResult(arguments)
        }
    }

    /// The `notes_attachment_bytes` tool, kept out of the `readTools` builder above.
    private var attachmentBytesTool: Tool {
        Tool(
            name: "notes_attachment_bytes",
            description:
                "Return one attachment's original bytes as base64 with its size and SHA-256, without writing any file. Get the attachment identifier from notes_attachments. Any kind of attachment can be read this way — an image, a PDF, an audio or video file, or another file — as long as its original file is downloaded to this Mac; a preview fallback is never returned in place of the original, and a locked note is refused. maxBytes caps the size (8 MiB by default, at most 25 MiB); a larger attachment is refused before it is read, and can be saved to a file with notes_save_attachment instead. This is iMCP+'s own answer to the Notes engine's fetch-attachment command, which notes_read_command exposed.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note @id (UUID) as returned by notes_fetch, or its x-coredata:// scriptIdentifier"
                    ),
                    "note_uuid": .string(
                        description:
                            "The note's UUID, under the spelling the Notes engine's fetch-attachment took; the same value id takes"
                    ),
                    "attachmentId": .string(
                        description:
                            "The attachment's @id from notes_attachments, or its x-coredata:// id from notes_list_attachments"
                    ),
                    "attachmentIdentifier": .string(
                        description:
                            "The attachment's identifier, under the spelling the Notes engine's fetch-attachment took"
                    ),
                    "attachment_identifier": .string(
                        description:
                            "The attachment's identifier, under the spelling the Notes engine's fetch-attachment took."
                    ),
                    "maxBytes": .integer(
                        description:
                            "Refuse an attachment larger than this, before reading it. At most 25 MiB; the default is 8 MiB",
                        default: .int(noteAttachmentBytesDefaultLimit),
                        minimum: 1,
                        maximum: noteAttachmentBytesMaximumLimit
                    ),
                    "max_bytes": .integer(
                        description: "The same limit as maxBytes, under the spelling the Notes engine took."
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Note Attachment Bytes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.fetchAttachmentBytesResult(arguments)
        }
    }

    // MARK: - Tags, Links, and Smart Folders

    /// A note with its contents, tags, and links, read from one snapshot.
    private struct NoteContext: Sendable {
        var note: TopoText.Note
        var content: TopoText.Note.Content
        var folders: [TopoText.Folder]
        var tags: [TopoText.Note.Tag]
        var links: [TopoText.Note.Link]
        var backlinks: [TopoText.Note.Link]
        /// What lookups found of the notes at the other ends of the links, by identifier.
        var others: [TopoText.Note.ID: LinkedNote]

        /// The properties that a note's tags and links add to its object in tool output.
        var inlineProperties: [String: Value] {
            var object = note.inlineProperties(tags: tags, links: links, others: others)
            if !backlinks.isEmpty {
                object["linkedFrom"] = .array(
                    backlinks.map { linkValue($0, direction: .incoming, other: others[$0.sourceID] ?? .unknown) }
                )
            }
            return object
        }
    }

    /// The note's record, for TopoText's editor, which needs it for the note's id and whether it is locked.
    /// Its contents are not read here: `notes_edit` plans against the bytes that the bridge reads.
    func noteForEditing(_ id: TopoText.Note.ID) async throws -> TopoText.Note {
        try checkDatabaseAccess()
        return try await withStore { store in
            try await store.withSnapshot { try $0.note(for: id) }
        }
    }

    private func readContext(for id: TopoText.Note.ID) async throws -> NoteContext {
        try checkDatabaseAccess()
        return try await withStore { store in
            try await store.withSnapshot { snapshot in
                let note = try snapshot.note(for: id)
                let content = try snapshot.content(for: id)
                let folders = try snapshot.folders()
                // A database that can't supply tags and links still gives the note without them.
                let tags = try readIfSupported { try snapshot.tags(for: [id]) }?[id] ?? []
                let links = try readIfSupported { try snapshot.links(from: [id]) }?[id] ?? []
                let backlinks = try readIfSupported { try snapshot.backlinks(to: id) } ?? []
                // The notes at the other ends of the links, for their titles, each looked up once.
                var others: [TopoText.Note.ID: LinkedNote] = [:]
                for other in links.map(\.targetID) + backlinks.map(\.sourceID) where others[other] == nil {
                    others[other] = try LinkedNote(lookingUp: { try snapshot.note(for: other).title })
                }
                return NoteContext(
                    note: note,
                    content: content,
                    folders: folders,
                    tags: tags,
                    links: links,
                    backlinks: backlinks,
                    others: others
                )
            }
        }
    }

    /// The note that `id` names as a result card draws it, read from the database as notes_read reads it,
    /// so checklists keep their state. Nil when it can't be read.
    func cardPage(id: String) async -> NoteCard.Page? {
        guard let noteID = try? await noteID(from: ["id": .string(id)]),
            let context = try? await readContext(for: noteID)
        else { return nil }
        let place = context.note.properties(in: context.folders)["isPartOf"]?.objectValue
        let title = context.note.title
        return NoteCard.Page(
            title: title.isEmpty ? "New Note" : title,
            markdown: NoteCard.withoutTitleLine(context.content.markdown(), title: title),
            folder: place?["name"]?.stringValue,
            account: place?["account"]?.stringValue
        )
    }

    private func smartFoldersResult() async throws -> Value {
        try checkDatabaseAccess()
        let (smartFolders, folders): ([TopoText.SmartFolder], [TopoText.Folder]) = try await withStore { store in
            try await store.withSnapshot { snapshot in
                let smartFolders = try snapshot.smartFolders()
                let folders = try snapshot.folders()
                return (smartFolders, folders)
            }
        }
        let names = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return .object([
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Smart Folders",
            "numberOfItems": .int(smartFolders.count),
            "itemListElement": .array(smartFolders.map { smartFolderValue($0, folderNames: names) }),
        ])
    }

    private func tagsResult(_ arguments: [String: Value]) async throws -> Value {
        let includesDeleted = try argument("includeRecentlyDeleted", in: arguments, as: \.boolValue) ?? false
        try checkDatabaseAccess()
        let summaries = try await withStore { try await $0.tags(includingRecentlyDeleted: includesDeleted) }
        let items: [Value] = summaries.map {
            .object(["name": .string($0.tag.text), "numberOfItems": .int($0.noteCount)])
        }
        return .object([
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Note Tags",
            "numberOfItems": .int(summaries.count),
            "itemListElement": .array(items),
        ])
    }

    /// What the database says a note holds, for a note named by its scripting id.
    ///
    /// The id is turned into the note's UUID by reading the database's own rows (`NotesIDMapper`).
    /// If the database can't be read, the NotesShared bridge is asked instead, which needs
    /// "Private Notes features" turned on; without either, this throws and the caller refuses.
    func linkCards(ofScriptedNote scriptingID: String) async throws -> [NoteLinkCard] {
        guard let uuid = try await idMapper.uuids(forScriptIDs: [scriptingID])[scriptingID],
            let id = TopoText.Note.ID(uuid)
        else { return [] }
        try checkDatabaseAccess()
        return try await withStore { store in
            try await store.withSnapshot { noteLinkCards(in: try $0.content(for: id)) }
        }
    }

    /// The attachment files an HTML export can embed for a note named by its scripting id:
    /// each image or file attachment's file, as TopoText finds it, or no file when Notes
    /// keeps it only in iCloud. Drawings and tables have no file to embed, and link cards
    /// are not files, so they are left out; the export's own references cover them.
    func exportAssets(ofScriptedNote scriptingID: String) async throws -> [NotesExportAsset] {
        guard let uuid = try await idMapper.uuids(forScriptIDs: [scriptingID])[scriptingID],
            let id = TopoText.Note.ID(uuid)
        else { return [] }
        try checkDatabaseAccess()
        return try await withStore { store in
            try await store.withSnapshot { snapshot in
                let content = try snapshot.content(for: id)
                var seen: Set<TopoText.Note.Attachment.ID> = []
                var assets: [NotesExportAsset] = []
                for paragraph in content.paragraphs {
                    for attachment in paragraph.runs.compactMap(\.attachment)
                    where !attachment.kind.isInline && seen.insert(attachment.id).inserted {
                        switch attachment.kind {
                        case .image, .scannedDocument, .pdf, .audio, .video, .file:
                            break
                        default:
                            continue
                        }
                        // A missing file is normal: Notes keeps some attachments only in iCloud.
                        let url = try? snapshot.fileURL(for: attachment.id)
                        assets.append(
                            NotesExportAsset(
                                identifier: attachment.id.description,
                                fileName: attachment.fileName ?? attachment.title ?? url?.lastPathComponent ?? "",
                                url: url,
                                typeIdentifier: attachment.typeIdentifier
                            )
                        )
                    }
                }
                return assets
            }
        }
    }

    /// The engine-shaped record a templated export renders for a note named by its scripting id,
    /// built from one database snapshot: the note's contents as blocks, its snapshot tags, and each
    /// attachment's file as TopoText finds it. Tables carry the rows TopoText decoded (none when it
    /// could not, and the renderer warns `table_decode_failed`); drawings carry SVG decoded through
    /// the NotesShared bridge (`drawing.get`, as `notes_list_drawings` reads it, then
    /// `NotesDrawingSVG`), and a drawing with no strokes decoded — Private Notes features off, the
    /// bridge missing or refusing, or a Paper fallback image — carries none, so the renderer warns
    /// `drawing_decode_failed` instead of fabricating an asset. Nil when the note has no database
    /// record or is locked; the caller then falls back to the note's scripting body.
    func templateRecord(ofScriptedNote scriptingID: String) async throws -> [String: Any]? {
        guard let uuid = try await idMapper.uuids(forScriptIDs: [scriptingID])[scriptingID],
            let id = TopoText.Note.ID(uuid)
        else { return nil }
        try checkDatabaseAccess()
        let gathered = try await withStore { store in
            try await store.withSnapshot {
                snapshot
                    -> (
                        note: TopoText.Note, content: TopoText.Note.Content, folders: [TopoText.Folder],
                        tags: [TopoText.Note.Tag], fileURLs: [String: URL], attachmentIDs: [String]
                    )?
                in
                let note = try snapshot.note(for: id)
                guard !note.isLocked else { return nil }
                let content = try snapshot.content(for: id)
                let folders = try snapshot.folders()
                // A database that can't supply tags still gives the record without them;
                // the caller's tag fallback below reads the body's own hashtags.
                let tags = try readIfSupported { try snapshot.tags(for: [id]) }?[id] ?? []
                var fileURLs: [String: URL] = [:]
                var attachmentIDs: [String] = []
                var seen: Set<TopoText.Note.Attachment.ID> = []
                for paragraph in content.paragraphs {
                    for attachment in paragraph.runs.compactMap(\.attachment)
                    where !attachment.kind.isInline && seen.insert(attachment.id).inserted {
                        attachmentIDs.append(attachment.id.description.uppercased())
                        // A missing file is normal: Notes keeps some attachments only in iCloud.
                        if let url = try? snapshot.fileURL(for: attachment.id) {
                            fileURLs[attachment.id.description.uppercased()] = url
                        }
                    }
                }
                return (note, content, folders, tags, fileURLs, attachmentIDs)
            }
        }
        guard let gathered else { return nil }
        let (note, content, folders, tags, fileURLs, attachmentIDs) = gathered

        // Drawing SVG, decoded by the bridge the way notes_list_drawings decodes it. Only a note
        // with a drawing asks the bridge, and any failure leaves the drawing without SVG (the
        // renderer warns and omits it), never a fabricated asset.
        var drawingSVG: [String: String] = [:]
        let hasDrawing = content.paragraphs.contains { paragraph in
            paragraph.runs.contains { $0.attachment?.kind == .drawing }
        }
        if hasDrawing, NotesPrivate.isEnabled(),
            let result = try? await NotesPrivate.perform(
                NotesPrivate.Request(action: "drawing.get", args: ["id": scriptingID])
            )
        {
            for entry in NotesPrivate.drawingsWithSVG(result)["drawings"] as? [[String: Any]] ?? [] {
                guard let identifier = entry["attachmentIdentifier"] as? String,
                    let svg = entry["svg"] as? String, !svg.isEmpty
                else { continue }
                drawingSVG[identifier.uppercased()] = svg
            }
        }

        // The numeric ids the renderer orders an export's attachments by (creation order), from
        // the scripting ids the mapper already knows; a note or attachment the mapper can't name
        // keeps the record's body order instead.
        var attachmentNumericIDs: [String: Int64] = [:]
        if !attachmentIDs.isEmpty,
            let scripts = try? await idMapper.scriptIDs(forUUIDs: attachmentIDs, kind: .attachment)
        {
            for (uuid, scriptID) in scripts {
                if let parsed = NotesScriptID(scriptID) {
                    attachmentNumericIDs[uuid.uppercased()] = parsed.primaryKey
                }
            }
        }
        var numericID: Int64?
        if let scripts = try? await idMapper.scriptIDs(forUUIDs: [id.description], kind: .note),
            let scriptID = scripts[id.description.uppercased()], let parsed = NotesScriptID(scriptID)
        {
            numericID = parsed.primaryKey
        }

        let folder = note.folderID.flatMap { folderID in folders.first { $0.id == folderID } }
        // Snapshot tag records first; a database that supplied none still has the body's hashtags.
        let tagNames =
            tags.isEmpty
            ? NoteTraits(content: content).tags.map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }
            : tags.map(\.name)
        return NotesTemplateExporter.topoRecord(
            identifier: id.description,
            numericID: numericID,
            title: note.title,
            folder: folder?.name ?? "",
            account: folder?.account?.name ?? "iCloud",
            created: note.creationDate,
            modified: note.modificationDate,
            tags: tagNames,
            folderIdentifier: note.folderID?.description,
            content: content,
            fileURLs: fileURLs,
            attachmentNumericIDs: attachmentNumericIDs,
            drawingSVG: drawingSVG
        )
    }

    func traits(ofScriptedNote scriptingID: String) async throws -> NoteTraits {
        guard let uuid = try await idMapper.uuids(forScriptIDs: [scriptingID])[scriptingID],
            let id = TopoText.Note.ID(uuid)
        else {
            throw ArgumentError.invalid("The Notes database has no note with the id \(scriptingID)")
        }
        try checkDatabaseAccess()
        return try await withStore { store in
            try await store.withSnapshot { snapshot in
                NoteTraits(content: try snapshot.content(for: id))
            }
        }
    }

    /// Finds the note one attachment identifier belongs to, by scanning the database's notes
    /// for an attachment with that id, as the Notes engine's attachment lookup does by SQL.
    ///
    /// The identifier is an attachment's UUID (`@id`), or its scripting id, which is turned
    /// into the UUID first. Locked notes are left out, as the engine leaves them out, and the
    /// scan stops after `metadataScanLimit` notes, so an attachment on a later note reports
    /// not found rather than holding the store open. Returns the scripting ids a save needs,
    /// with the attachment's file name.
    func locateAttachment(identifier: String) async throws -> NotesLocatedAttachment? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let wanted =
            UUID(uuidString: trimmed) != nil
            ? trimmed.uppercased()
            : try await idMapper.uuids(forScriptIDs: [trimmed])[trimmed]
        guard let wanted else { return nil }
        try checkDatabaseAccess()
        let found = try await withStore { store in
            try await store.withSnapshot { snapshot -> (noteUUID: String, attachmentUUID: String, fileName: String)? in
                var request = TopoText.Note.FetchRequest(
                    limit: TopoText.Note.FetchRequest.maximumLimit,
                    scanLimit: TopoText.Note.FetchRequest.maximumScanLimit
                )
                var scanned = 0
                scan: for _ in 0 ..< NoteStatistics.pageLimit {
                    let result = try snapshot.search(request)
                    for note in result.notes {
                        scanned += 1
                        if scanned > Self.metadataScanLimit { break scan }
                        guard !note.isLocked, let content = try? snapshot.content(for: note.id) else { continue }
                        for paragraph in content.paragraphs {
                            for attachment in paragraph.runs.compactMap(\.attachment) where !attachment.kind.isInline {
                                if attachment.id.description.caseInsensitiveCompare(wanted) == .orderedSame {
                                    let name = attachment.fileName ?? attachment.title ?? ""
                                    return (note.id.description, attachment.id.description, name)
                                }
                            }
                        }
                    }
                    guard let next = result.nextCursor else { break }
                    request.cursor = next
                }
                return nil
            }
        }
        guard let found else { return nil }
        let noteScripts = try await idMapper.scriptIDs(forUUIDs: [found.noteUUID], kind: .note)
        let attachmentScripts = try await idMapper.scriptIDs(forUUIDs: [found.attachmentUUID], kind: .attachment)
        guard let noteScriptID = noteScripts[found.noteUUID.uppercased()] ?? noteScripts.values.first,
            let attachmentScriptID = attachmentScripts[found.attachmentUUID.uppercased()]
                ?? attachmentScripts.values.first
        else { return nil }
        return NotesLocatedAttachment(
            noteScriptID: noteScriptID,
            attachmentScriptID: attachmentScriptID,
            fileName: found.fileName
        )
    }

    /// The shared notes, read from the database's own rows, because TopoText doesn't read sharing.
    func sharedNoteUUIDs() async throws -> Set<String> {
        try await withNotesFolder { folder in
            try NotesIDTable.sharedNoteUUIDs(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName)
            )
        }
    }

    /// The Quick Notes, read from the database's own rows, because TopoText doesn't expose the flag.
    func quickNoteUUIDs() async throws -> Set<String> {
        try await withNotesFolder { folder in
            try NotesIDTable.quickNoteUUIDs(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName)
            )
        }
    }

    /// The locked notes with no folder, read from the database's own rows: no listing
    /// reaches a folderless note, and the engine's `locked` command lists these rows
    /// precisely because a missing folder is one reason to surface them.
    func lockedFolderlessNotes() async throws -> [NotesLockedFolderlessNote] {
        try await withNotesFolder { folder in
            try NotesIDTable.lockedFolderlessNotes(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName)
            )
        }
    }

    /// The tombstoned notes, read from the database's own rows: no listing reaches a note
    /// marked for deletion, and the engine's `trash --all` lists these rows precisely
    /// because they are pending permanent deletion.
    func tombstonedNotes() async throws -> [NotesTombstonedNote] {
        try await withNotesFolder { folder in
            try NotesIDTable.tombstonedNotes(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName)
            )
        }
    }

    /// One tombstoned note as a fetch row, in the shape `notes_fetch` rows take, marked
    /// `tombstoned` so a client can tell it from a note still in Recently Deleted.
    /// Internal so tests can check the shape.
    static func tombstonedProperties(_ note: NotesTombstonedNote) -> [String: Value] {
        var object: [String: Value] = [
            "@id": .string(note.identifier),
            "name": .string(note.title.isEmpty ? "New Note" : note.title),
            "tombstoned": .bool(true),
            "deleted": .bool(true),
        ]
        if let id = TopoText.Note.ID(note.identifier) {
            object["url"] = .string(noteURL(for: id))
        }
        if let snippet = note.snippet {
            object["abstract"] = .string(snippet)
        }
        if let created = note.created {
            object["dateCreated"] = .string(created.formatted(.iso8601))
        }
        if let modified = note.modified {
            object["dateModified"] = .string(modified.formatted(.iso8601))
        }
        if let folderTitle = note.folderTitle {
            object["folder"] = .string(folderTitle)
        }
        return object
    }

    /// One folderless locked note as a fetch row, in the shape `notes_fetch` rows take
    /// (no folder, so no `isPartOf`). Internal so tests can check the shape.
    static func folderlessLockedProperties(_ note: NotesLockedFolderlessNote) -> [String: Value] {
        var object: [String: Value] = [
            "@id": .string(note.identifier),
            "name": .string(note.title.isEmpty ? "New Note" : note.title),
            "isLocked": .bool(true),
        ]
        if let id = TopoText.Note.ID(note.identifier) {
            object["url"] = .string(noteURL(for: id))
        }
        if let snippet = note.snippet {
            object["abstract"] = .string(snippet)
        }
        if let created = note.created {
            object["dateCreated"] = .string(created.formatted(.iso8601))
        }
        if let modified = note.modified {
            object["dateModified"] = .string(modified.formatted(.iso8601))
        }
        if let passwordHint = note.passwordHint {
            object["passwordHint"] = .string(passwordHint)
        }
        return object
    }

    // MARK: - Database Access

    /// Ensures the Notes database is readable, asking the user to grant access if needed.
    ///
    /// The grant has to cover the `group.com.apple.notes` folder, not just the database file.
    /// The store is a WAL-mode SQLite database, so SQLite also opens the `-wal` and `-shm`
    /// files next to it, and Notes writes recent edits to the log first.
    ///
    /// Only the menu-bar toggle calls this, through `activate()`;
    /// tool calls use `checkDatabaseAccess()` instead.
    private func requestDatabaseAccess() async throws {
        if canAccessDatabaseAtDefaultPath {
            log.debug("Using Notes database at default path")
            return
        }

        if canAccessDatabaseUsingBookmark {
            log.debug("Using Notes database from stored bookmark")
            return
        }

        log.debug("Opening folder picker for manual Notes folder selection")
        guard try await showDatabaseAccessAlert() else {
            throw DatabaseAccessError.userDeclinedAccess
        }

        guard let selectedURL = try await showFolderPicker() else {
            // Dismissing the picker is the same answer as Cancel on the alert.
            throw DatabaseAccessError.userDeclinedAccess
        }

        // The picker grants access to the folder for as long as the app runs.
        try await TopoText.Store(root: selectedURL, configuration: notesStoreConfiguration).checkAccess()

        try storeBookmark(for: selectedURL)
        log.debug("Granted access to Notes database")
    }

    /// Throws unless the Notes database is readable, without asking for access.
    ///
    /// A tool call can arrive when nobody is at the Mac,
    /// so it must not park the server behind an alert or a folder picker,
    /// and concurrent calls must not stack them.
    /// The error tells the client how to grant access from the iMCP menu instead.
    func checkDatabaseAccess() throws {
        if notesDirectoryOverride != nil {
            guard canAccessDatabaseAtDefaultPath else {
                throw DatabaseAccessError.accessNotGranted
            }
            return
        }
        if canAccessDatabaseAtDefaultPath {
            return
        }
        guard UserDefaults.standard.data(forKey: notesContainerBookmarkKey) != nil else {
            throw DatabaseAccessError.accessNotGranted
        }
        guard canAccessDatabaseUsingBookmark else {
            throw DatabaseAccessError.grantUnusable
        }
    }

    // MARK: - Identifiers

    /// Reads the database's own rows to turn a note's or folder's UUID into the scripting id and back.
    var databaseIDMapper: NotesDatabaseIDMapper {
        let box = UncheckedServiceBox(service: self)
        return NotesDatabaseIDMapper { read in
            try await box.service.withNotesFolder { folder in
                try box.service.checkDatabaseAccess()
                return try read(folder)
            }
        }
    }

    /// Reads a note's attachment rows from the database, for the guard on moves and deletes.
    var attachmentReader: NotesDatabaseAttachmentReader {
        let box = UncheckedServiceBox(service: self)
        return NotesDatabaseAttachmentReader { read in
            try await box.service.withNotesFolder { folder in
                try box.service.checkDatabaseAccess()
                return try read(folder)
            }
        }
    }

    /// The live ordinary folders of the Notes database as plain records, for the sync push's
    /// folder verification before Notes is quit. Recently deleted folders are left out, as the
    /// Notes engine's store read leaves them out; smart folders are a separate listing.
    func syncVerifyFolderRecords() async throws -> [NotesSyncPush.FolderRecord] {
        try checkDatabaseAccess()
        let snapshot = try await self.withStore { store in
            try await store.withSnapshot { (try $0.folders(), try $0.accounts()) }
        }
        let accountNames = Dictionary(
            snapshot.1.map { ($0.id.description.lowercased(), $0.name ?? "Unnamed Account") },
            uniquingKeysWith: { first, _ in first }
        )
        let live = snapshot.0.filter { !$0.isRecentlyDeleted }
        let byID = Dictionary(
            live.map { ($0.id.description.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return live.map { folder in
            let account =
                folder.account?.name
                ?? folder.account.flatMap { accountNames[$0.id.description.lowercased()] }
                ?? "Unnamed Account"
            let parent = folder.parentID.flatMap { byID[$0.description.lowercased()] }
            return NotesSyncPush.FolderRecord(
                identifier: folder.id.description,
                name: folder.name,
                account: account,
                parent: parent?.name,
                parentIdentifier: folder.parentID?.description ?? ""
            )
        }
    }

    /// Reads a folder and the folders inside it from the database, for `notes_delete_folder`.
    var folderTreeReader: NotesDatabaseFolderTreeReader {
        let box = UncheckedServiceBox(service: self)
        return NotesDatabaseFolderTreeReader { read in
            try await box.service.withNotesFolder { folder in
                try box.service.checkDatabaseAccess()
                return try read(folder)
            }
        }
    }

    /// The database, and the NotesShared bridge when the database can't be read.
    var idMapper: any NotesIDMapping {
        FallbackNotesIDMapper(primary: databaseIDMapper, fallback: NotesBridgeIDMapper.live)
    }

    /// The note that an `id` argument names, whether by UUID or by scripting id.
    private func noteID(from arguments: [String: Value]) async throws -> TopoText.Note.ID {
        // `note_id` is the spelling the Notes engine's tools took, accepted here so a caller
        // moving from an engine tool to its native replacement keeps its argument.
        let argument = try aliasedArgument(["id", "note_id", "note_uuid"], in: arguments, as: \.stringValue)
        guard let argument else {
            throw ArgumentError.invalid("id is required")
        }
        let text = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = NotesScriptID(text), parsed.kind == .note {
            guard let uuid = try await idMapper.uuids(forScriptIDs: [text])[text], let id = TopoText.Note.ID(uuid)
            else {
                throw ArgumentError.invalid("no note has the id \(text); use notes_fetch to find notes")
            }
            return id
        }
        guard let id = TopoText.Note.ID(await storedIdentifier(text, kind: .note)) else {
            throw ArgumentError.invalid("id must be the UUID (@id) or the x-coredata:// id of a note")
        }
        return id
    }

    /// A folder argument as `folderIDs(matching:in:)` takes it: a folder's scripting id
    /// turned into its UUID, anything else (a name, a path, an `@id`) left as given.
    private func resolvedFolderArgument(_ argument: String) async throws -> String {
        let given = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NotesScriptID(given)?.kind == .folder else { return argument }
        guard let uuid = try await idMapper.uuids(forScriptIDs: [given])[given] else {
            throw ArgumentError.invalid("no folder has the id \(given); use notes_folders to list them")
        }
        return uuid
    }

    /// The folders a folder and account argument together scope a search to, or `nil` for every folder.
    fileprivate static func scopedFolderIDs(
        folderArgument: String?,
        accountArgument: String?,
        in folders: [TopoText.Folder]
    ) throws -> Set<TopoText.Folder.ID>? {
        var scope: Set<TopoText.Folder.ID>?
        if let folderArgument {
            scope = try Self.folderIDs(matching: folderArgument, in: folders)
        }
        if let accountArgument {
            let accountIDs = try Self.accountFolderIDs(matching: accountArgument, in: folders)
            if let folderArgument {
                let both = (scope ?? []).intersection(accountIDs)
                guard !both.isEmpty else {
                    throw ArgumentError.invalid(
                        "\"\(folderArgument)\" is not in account \"\(accountArgument)\""
                    )
                }
                scope = both
            } else {
                scope = accountIDs
            }
        }
        return scope
    }

    /// A UUID in the spelling the database stores it, whatever case it was given in.
    ///
    /// TopoText finds a row by comparing the identifier exactly, and older notes and folders keep a lowercase
    /// UUID. When the database can't be read or has no such row, the text is returned as given.
    func storedIdentifier(_ text: String, kind: NotesIDKind) async -> String {
        guard UUID(uuidString: text) != nil else { return text }
        let found = try? await idMapper.storedUUIDs(forUUIDs: [text], kind: kind)
        return found?[text.uppercased()] ?? text
    }

    /// Adds `identifier` (the UUID) and `scriptIdentifier` to each note and folder in a result,
    /// so a client can pass either to any Notes tool.
    /// A note or folder that the database can't give a scripting id for is left as it is.
    func withScriptIdentifiers(_ result: Value) async -> Value {
        let ids = NotesScriptIdentifierAnnotator.ids(in: result)
        guard !ids.isEmpty else { return result }
        let mapper = databaseIDMapper
        var scriptIDs: [String: String] = [:]
        for kind in [NotesIDKind.note, .folder] {
            if let found = try? await mapper.scriptIDs(forUUIDs: ids, kind: kind) { scriptIDs.merge(found) { $1 } }
        }
        return NotesScriptIdentifierAnnotator.annotate(result, scriptIDs: scriptIDs)
    }

    // MARK: - Tool Results

    private func attachmentsResult(
        _ arguments: [String: Value],
        firstImage: Bool = false
    ) async throws -> Value {
        let id = try await self.noteID(from: arguments)

        try self.checkDatabaseAccess()
        let attachments = try await self.withStore { store in
            try await store.withSnapshot { snapshot in
                let content = try snapshot.content(for: id)
                return attachmentValues(in: content) { attachment in
                    // A missing file is normal: Notes keeps some attachments only in iCloud.
                    guard let url = try? snapshot.fileURL(for: attachment.id) else { return nil }
                    return try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                }
            }
        }

        // Notes hides an attachment that it has marked for deletion, and removes it when it quits. notes_get and
        // the scripting count don't see it, so it is left out here too, and said to be left out.
        let marked = await markedAttachmentIDs(ofNote: id)
        let (kept, hidden) = withoutMarkedAttachments(attachments, markedIDs: marked)
        // The lead visual is picked from what is shown, so an attachment Notes has marked
        // for deletion is never handed back as the note's first image.
        let shown: [Value]
        if firstImage,
            let index = firstImageIndex(kinds: kept.map { $0.objectValue?["kind"]?.stringValue ?? "" })
        {
            shown = [kept[index]]
        } else {
            shown = firstImage ? [] : kept
        }
        var result: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Note Attachments",
            "url": .string(noteURL(for: id)),
            "numberOfItems": .int(shown.count),
            "itemListElement": .array(shown),
        ]
        if hidden > 0 {
            result["numberOfAttachmentsMarkedForDeletion"] = .int(hidden)
            result["markedForDeletionNote"] = .string(markedForDeletionNote)
        }
        return .object(result)
    }

    /// The `notes_attachment_image` result: one image attachment (or one page of a scan) as image
    /// content, with its sizes and digest as structured content, as the engine's `notes_fetch_image`
    /// answers. The file TopoText finds may be a preview when the original is not downloaded here.
    private func fetchAttachmentImageResult(_ arguments: [String: Value]) async throws -> Value {
        let attachmentValue = try aliasedArgument(
            ["attachmentId", "attachmentIdentifier", "attachment_identifier"],
            in: arguments,
            as: \.stringValue
        )
        guard
            let attachmentText = attachmentValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !attachmentText.isEmpty
        else {
            throw ArgumentError.invalid("attachmentId is required")
        }
        let maxDimension =
            try aliasedArgument(["maxDimension", "max_dimension"], in: arguments, as: \.intValue) ?? 2048
        guard (64 ... 8192).contains(maxDimension) else {
            throw ArgumentError.invalid("maxDimension must be between 64 and 8192")
        }
        let maxBytesRequested = try aliasedArgument(["maxBytes", "max_bytes"], in: arguments, as: \.intValue)
        if let maxBytesRequested, !(1 ... 25_000_000).contains(maxBytesRequested) {
            throw ArgumentError.invalid("maxBytes must be between 1 and 25000000")
        }
        let original = try self.argument("original", in: arguments, as: \.boolValue) ?? false
        let page = try self.argument("page", in: arguments, as: \.intValue) ?? 1
        guard (1 ... 1000).contains(page) else {
            throw ArgumentError.invalid("page must be between 1 and 1000")
        }
        let id = try await self.noteID(from: arguments)
        let wanted: String
        if let parsed = NotesScriptID(attachmentText), parsed.kind == .attachment,
            let uuid = try await idMapper.uuids(forScriptIDs: [attachmentText])[attachmentText]
        {
            wanted = uuid
        } else {
            wanted = attachmentText
        }
        try self.checkDatabaseAccess()
        // The byte limit comes first, so the read below can refuse while it
        // reads instead of loading a multi-gigabyte attachment whole and only
        // then saying no (the chunked pattern notes_attachment_bytes uses).
        let limit = noteImageByteLimit(original: original, requested: maxBytesRequested)
        let (isScan, data, attachmentID) = try await self.withStore { store in
            try await store.withSnapshot { snapshot -> (Bool, Data, String) in
                let content = try snapshot.content(for: id)
                var found: TopoText.Note.Attachment?
                var seen: Set<TopoText.Note.Attachment.ID> = []
                for paragraph in content.paragraphs {
                    for run in paragraph.runs {
                        guard let attachment = run.attachment, seen.insert(attachment.id).inserted else {
                            continue
                        }
                        if attachment.id.description.caseInsensitiveCompare(wanted) == .orderedSame {
                            found = attachment
                        }
                    }
                }
                guard let attachment = found else {
                    throw ArgumentError.invalid(
                        "no attachment has the id \(attachmentText); use notes_attachments to list them"
                    )
                }
                guard attachment.kind == .image || attachment.kind == .scannedDocument else {
                    throw ArgumentError.invalid("that attachment is not an image")
                }
                guard let url = try snapshot.fileURL(for: attachment.id) else {
                    throw ArgumentError.invalid(
                        "that attachment is not downloaded to this Mac; save it with notes_save_attachment"
                    )
                }
                if let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
                    fileSize > limit
                {
                    throw ArgumentError.invalid(
                        "that attachment is \(fileSize) bytes, over the \(limit)-byte limit; "
                            + "save it to a file with notes_save_attachment"
                    )
                }
                let data: Data
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    var read = Data()
                    while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                        read.append(chunk)
                        if read.count > limit {
                            throw ArgumentError.invalid(
                                "that attachment grew past the \(limit)-byte limit while it was read; fetch it again"
                            )
                        }
                    }
                    data = read
                } catch let error as ArgumentError {
                    throw error
                } catch {
                    throw ArgumentError.invalid(
                        "could not read that attachment: \(error.localizedDescription)"
                    )
                }
                return (attachment.kind == .scannedDocument, data, attachment.id.description)
            }
        }
        guard data.count <= limit else {
            throw ArgumentError.invalid(
                "that attachment is \(data.count) bytes, over the \(limit)-byte limit; "
                    + "save it to a file with notes_save_attachment"
            )
        }
        var structured: [String: Value] = [
            "attachmentIdentifier": .string(attachmentID),
            "identifier": .string(id.description),
            "originalBytes": .int(data.count),
            "sha256": .string(sha256Hex(data)),
        ]
        let mime: String
        let returned: Data
        let block: Value
        if isScan {
            guard let pdf = PDFDocument(data: data) else {
                throw ArgumentError.invalid("could not read that scanned document")
            }
            structured["pageCount"] = .int(pdf.pageCount)
            if original {
                mime = "application/pdf"
                returned = data
                block = .object([
                    "type": .string("resource"),
                    "resource": .object([
                        "uri": .string("notes-attachment://\(attachmentID).pdf"),
                        "mimeType": .string(mime),
                        "blob": .string(data.base64EncodedString()),
                    ]),
                ])
            } else {
                guard page <= pdf.pageCount, let pdfPage = pdf.page(at: page - 1) else {
                    throw ArgumentError.invalid(
                        "page \(page) is beyond the scan's \(pdf.pageCount) pages"
                    )
                }
                let box = pdfPage.bounds(for: .mediaBox)
                guard box.width.isFinite, box.height.isFinite else {
                    throw ArgumentError.invalid("that PDF page has no usable size")
                }
                let longest = max(box.width, box.height, 1)
                let scale = min(1, Double(maxDimension) / Double(longest))
                let size = NSSize(width: max(1, box.width * scale), height: max(1, box.height * scale))
                let image = pdfPage.thumbnail(of: size, for: .mediaBox)
                guard let tiff = image.tiffRepresentation,
                    let bitmap = NSBitmapImageRep(data: tiff),
                    let png = bitmap.representation(using: .png, properties: [:])
                else {
                    throw ArgumentError.invalid("could not draw that page as an image")
                }
                mime = "image/png"
                returned = png
                structured["page"] = .int(page)
                structured["width"] = .int(Int(size.width.rounded()))
                structured["height"] = .int(Int(size.height.rounded()))
                block = .object([
                    "type": .string("image"),
                    "data": .string(png.base64EncodedString()),
                    "mimeType": .string(mime),
                ])
            }
        } else if original {
            guard let sniffed = sniffImageMimeType(data) else {
                throw ArgumentError.invalid(
                    "that attachment isn't an image this tool can return (PNG, JPEG, GIF, WebP, TIFF, BMP, or HEIC)"
                )
            }
            mime = sniffed
            returned = data
            block = .object([
                "type": .string("image"),
                "data": .string(data.base64EncodedString()),
                "mimeType": .string(mime),
            ])
        } else {
            guard
                let scaled = ImageDownscale.scaled(
                    data,
                    maxDimension: maxDimension,
                    mimeType: sniffImageMimeType(data)
                )
            else {
                throw ArgumentError.invalid(
                    "could not read that image; call again with original=true for its own bytes "
                        + "(up to 8 MiB), or save it to a file with notes_save_attachment"
                )
            }
            mime = scaled.mimeType
            returned = scaled.data
            structured["width"] = .int(scaled.width)
            structured["height"] = .int(scaled.height)
            structured["originalWidth"] = .int(scaled.originalWidth)
            structured["originalHeight"] = .int(scaled.originalHeight)
            block = .object([
                "type": .string("image"),
                "data": .string(scaled.data.base64EncodedString()),
                "mimeType": .string(mime),
            ])
        }
        structured["mimeType"] = .string(mime)
        structured["bytes"] = .int(returned.count)
        let structuredValue = Value.object(structured)
        ToolCallContext.reply?.set(
            ToolReply(content: [block], structuredContent: structuredValue, meta: nil, isError: false)
        )
        return structuredValue
    }

    /// The `notes_attachment_bytes` result: one attachment's original bytes, capped before
    /// reading, as the engine's `fetch-attachment` answers. A fallback preview (the file
    /// TopoText finds first for a drawing or a scan) is refused rather than returned as
    /// the original, and a file that changes size while it is read is refused.
    private func fetchAttachmentBytesResult(_ arguments: [String: Value]) async throws -> Value {
        let attachmentValue = try aliasedArgument(
            ["attachmentId", "attachmentIdentifier", "attachment_identifier"],
            in: arguments,
            as: \.stringValue
        )
        guard
            let attachmentText = attachmentValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !attachmentText.isEmpty
        else {
            throw ArgumentError.invalid("attachmentId is required")
        }
        let limit =
            try aliasedArgument(["maxBytes", "max_bytes"], in: arguments, as: \.intValue)
            ?? noteAttachmentBytesDefaultLimit
        guard (1 ... noteAttachmentBytesMaximumLimit).contains(limit) else {
            throw ArgumentError.invalid(
                "maxBytes must be between 1 and \(noteAttachmentBytesMaximumLimit)"
            )
        }
        let id = try await self.noteID(from: arguments)
        let wanted: String
        if let parsed = NotesScriptID(attachmentText), parsed.kind == .attachment,
            let uuid = try await idMapper.uuids(forScriptIDs: [attachmentText])[attachmentText]
        {
            wanted = uuid
        } else {
            wanted = attachmentText
        }
        try self.checkDatabaseAccess()
        let (kind, uti, filename, url) = try await self.withStore { store in
            try await store.withSnapshot {
                snapshot
                    -> (String, String?, String, URL) in
                let content = try snapshot.content(for: id)
                var found: TopoText.Note.Attachment?
                var seen: Set<TopoText.Note.Attachment.ID> = []
                for paragraph in content.paragraphs {
                    for run in paragraph.runs {
                        guard let attachment = run.attachment, seen.insert(attachment.id).inserted else {
                            continue
                        }
                        if attachment.id.description.caseInsensitiveCompare(wanted) == .orderedSame {
                            found = attachment
                        }
                    }
                }
                guard let attachment = found else {
                    throw ArgumentError.invalid(
                        "no attachment has the id \(attachmentText); use notes_attachments to list them"
                    )
                }
                guard !attachment.kind.isInline else {
                    throw ArgumentError.invalid("that attachment is text within the note, not a file")
                }
                guard let url = try snapshot.fileURL(for: attachment.id) else {
                    throw ArgumentError.invalid(
                        "that attachment is not downloaded to this Mac; save it with notes_save_attachment"
                    )
                }
                let name = attachment.fileName ?? url.lastPathComponent
                return (attachment.kind.label, attachment.typeIdentifier, name, url)
            }
        }
        guard !isNoteAttachmentFallback(url) else {
            throw ArgumentError.invalid(
                "only a preview of that attachment is downloaded to this Mac, not its original file; "
                    + "save it with notes_save_attachment"
            )
        }
        let sizeBefore = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        if let sizeBefore, sizeBefore > limit {
            throw ArgumentError.invalid(
                "that attachment is \(sizeBefore) bytes, over the \(limit)-byte limit; "
                    + "save it to a file with notes_save_attachment"
            )
        }
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var read = Data()
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                read.append(chunk)
                if read.count > limit {
                    throw ArgumentError.invalid(
                        "that attachment grew past the \(limit)-byte limit while it was read; fetch it again"
                    )
                }
            }
            data = read
        } catch let error as ArgumentError {
            throw error
        } catch {
            throw ArgumentError.invalid(
                "could not read that attachment: \(error.localizedDescription)"
            )
        }
        if let sizeBefore,
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) != sizeBefore
        {
            throw ArgumentError.invalid("that attachment changed while it was read; fetch it again")
        }
        return noteAttachmentBytesValue(
            noteIdentifier: id.description,
            attachmentIdentifier: wanted,
            kind: kind,
            uti: uti,
            filename: filename,
            data: data
        )
    }

    /// What a result says about attachments it left out because Notes marked them for deletion.
    private var markedForDeletionNote: String {
        "Notes has marked these attachments for deletion and removes them when it quits, so they are not listed. A note in Recently Deleted can be put back with notes_recover, which clears the marks while the files still exist."
    }

    /// The ids (the attachments' UUIDs) of the note's attachments that Notes has marked for deletion, or none
    /// when the database can't say.
    private func markedAttachmentIDs(ofNote id: TopoText.Note.ID) async -> Set<String> {
        let uuid = id.description
        guard let scriptID = (try? await databaseIDMapper.scriptIDs(forUUIDs: [uuid], kind: .note))?[uuid],
            let state = try? await attachmentReader.state(ofNote: scriptID)
        else { return [] }
        return Set(state.rows.filter { $0.markedForDeletion }.map { $0.id.uppercased() })
    }

    private func accountsResult() async throws -> Value {
        try self.checkDatabaseAccess()
        let (accounts, folders) = try await self.withStore { store in
            try await store.withSnapshot { (try $0.accounts(), try $0.folders()) }
        }

        let items = accounts.map { account -> Value in
            let own = folders.filter { $0.account?.id == account.id }
            let live = own.filter { !$0.isRecentlyDeleted }
            var object: [String: Value] = [
                "@id": .string(account.id.description),
                "name": .string(account.name ?? "Unnamed Account"),
                "numberOfFolders": .int(live.count),
                "numberOfItems": .int(live.reduce(0) { $0 + $1.noteCount }),
            ]
            let deleted = own.filter(\.isRecentlyDeleted).reduce(0) { $0 + $1.noteCount }
            if deleted > 0 {
                object["numberOfRecentlyDeletedItems"] = .int(deleted)
            }
            return .object(object)
        }
        return [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Note Accounts",
            "numberOfItems": .int(items.count),
            "itemListElement": .array(items),
        ]
    }

    /// The `notes_recent_changes` result: note metadata from one store snapshot, paged by
    /// `recentChangePage` in the engine's newest-first or oldest-first order.
    private func recentChangesResult(_ arguments: [String: Value]) async throws -> Value {
        let limit = try self.argument("limit", in: arguments, as: \.intValue) ?? 25
        guard (1 ... 10_000).contains(limit) else {
            throw ArgumentError.invalid("limit must be between 1 and 10000")
        }
        let sinceText = try self.argument("since", in: arguments, as: \.stringValue)
        let changedAfterText = try self.argument("changedAfter", in: arguments, as: \.stringValue)
        let changedAfterEngineText = try self.argument("changed_after", in: arguments, as: \.stringValue)
        let changedText = changedAfterText ?? changedAfterEngineText
        let since: Double?
        let changedAfter: RecentChangeBound?
        do {
            since = try sinceText.map { try appleSeconds(fromSinceText: $0) }
            changedAfter = try changedText.map { try recentChangeBound(from: $0) }
        } catch let error as RecentChangeError {
            throw ArgumentError.invalid(error.message)
        }
        if since != nil && changedAfter != nil {
            throw ArgumentError.invalid("Pass since or changed_after, not both")
        }
        let givenFolder = try self.argument("folder", in: arguments, as: \.stringValue)
        let folderArgument: String?
        if let givenFolder {
            folderArgument = try await self.resolvedFolderArgument(givenFolder)
        } else {
            folderArgument = nil
        }
        let accountArgument = try self.argument("account", in: arguments, as: \.stringValue)

        try self.checkDatabaseAccess()
        let (pageNotes, folders, truncated) = try await self.withStore { store in
            try await store.withSnapshot { snapshot -> ([TopoText.Note], [TopoText.Folder], Bool) in
                let folders = try snapshot.folders()
                let scope = try Self.scopedFolderIDs(
                    folderArgument: folderArgument,
                    accountArgument: accountArgument,
                    in: folders
                )
                var request = TopoText.Note.FetchRequest(
                    folderIDs: scope,
                    includesRecentlyDeleted: true,
                    limit: TopoText.Note.FetchRequest.maximumLimit,
                    scanLimit: TopoText.Note.FetchRequest.maximumScanLimit
                )
                var notes: [TopoText.Note] = []
                var truncated = false
                for pageIndex in 0 ..< NoteStatistics.pageLimit {
                    let result = try snapshot.search(request)
                    notes.append(contentsOf: result.notes)
                    guard let next = result.nextCursor else { break }
                    if pageIndex == NoteStatistics.pageLimit - 1 { truncated = true }
                    request.cursor = next
                }
                let live = notes.filter { !$0.isRecentlyDeleted }
                let rows = live.map { RecentChangeRow(id: $0.id.description, modified: $0.modificationDate) }
                let page: [RecentChangeRow]
                do {
                    page = try recentChangePage(
                        rows: rows,
                        limit: limit,
                        since: since,
                        changedAfter: changedAfter
                    )
                } catch let error as RecentChangeError {
                    throw ArgumentError.invalid(error.message)
                }
                let byID = Dictionary(live.map { ($0.id.description, $0) }, uniquingKeysWith: { first, _ in first })
                return (page.compactMap { byID[$0.id] }, folders, truncated)
            }
        }

        var list: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Recent Changes",
            "numberOfItems": .int(pageNotes.count),
            "itemListElement": .array(
                pageNotes.map { note in
                    var object = note.properties(in: folders)
                    object["identifier"] = .string(note.id.description)
                    if let checkpoint = appleCheckpointToken(for: note.modificationDate) {
                        object["modifiedCheckpoint"] = .string(checkpoint)
                    }
                    if changedAfter != nil {
                        object["changeCursor"] = .string(
                            changeCursorToken(id: note.id.description, modified: note.modificationDate)
                        )
                    }
                    return .object(object)
                }
            ),
        ]
        if truncated {
            list["description"] = .string(
                "The listing stopped after \(NoteStatistics.pageLimit * TopoText.Note.FetchRequest.maximumLimit) notes, "
                    + "so a larger library has more changes. Narrow it with folder, since, or changed_after."
            )
        }
        return await self.withScriptIdentifiers(.object(list))
    }

    /// Gives a note-link chip the title of the note it points to when the chip itself carries
    /// none (its label is still its address), as the engine resolves linked titles.
    private func enrichNoteLinkTitles(
        _ entries: [Value],
        in snapshot: TopoText.Store.Snapshot
    ) -> [Value] {
        var titles: [String: String] = [:]
        func title(forTarget target: String) -> String? {
            if let cached = titles[target] {
                return cached.isEmpty ? nil : cached
            }
            var found = ""
            if let targetID = TopoText.Note.ID(target.uppercased()) {
                found = (try? snapshot.note(for: targetID).title) ?? ""
            }
            titles[target] = found
            return found.isEmpty ? nil : found
        }
        return entries.map { entry in
            guard var object = entry.objectValue,
                object["kind"]?.stringValue == "note",
                let url = object["url"]?.stringValue,
                object["title"]?.stringValue == url,
                let target = object["targetNote"]?.stringValue,
                let title = title(forTarget: target)
            else { return entry }
            object["title"] = .string(title)
            return .object(object)
        }
    }

    /// The `notes_list_links` result: one note's links, or the links across a folder, an
    /// account, or every note (newest first), deduplicated as the engine deduplicates them.
    private func linkListResult(_ arguments: [String: Value]) async throws -> Value {
        let includeInline =
            try aliasedArgument(["includeInline", "include_inline"], in: arguments, as: \.boolValue) ?? false
        let idArgument = try self.argument("id", in: arguments, as: \.stringValue)
        let noteIDArgument = try self.argument("note_id", in: arguments, as: \.stringValue)

        try self.checkDatabaseAccess()
        if idArgument != nil || noteIDArgument != nil {
            let id = try await self.noteID(from: arguments)
            let (entries, title) = try await self.withStore { store in
                try await store.withSnapshot { snapshot -> ([Value], String) in
                    let note = try snapshot.note(for: id)
                    let content = try snapshot.content(for: id)
                    var entries = noteLinkEntries(
                        in: content,
                        noteIdentifier: id.description,
                        includeInlineLinks: true
                    )
                    entries = self.enrichNoteLinkTitles(entries, in: snapshot)
                    return (entries, note.title)
                }
            }
            let titled = entries.map { entry -> Value in
                guard var object = entry.objectValue else { return entry }
                object["noteTitle"] = .string(title.isEmpty ? "New Note" : title)
                return .object(object)
            }
            return .object([
                "@context": "https://schema.org",
                "@type": "ItemList",
                "name": "Note Links",
                "numberOfItems": .int(titled.count),
                "itemListElement": .array(titled),
            ])
        }

        let givenFolder = try self.argument("folder", in: arguments, as: \.stringValue)
        let folderArgument: String?
        if let givenFolder {
            folderArgument = try await self.resolvedFolderArgument(givenFolder)
        } else {
            folderArgument = nil
        }
        let accountArgument = try self.argument("account", in: arguments, as: \.stringValue)

        let (entries, truncated, unreadableCount) = try await self.withStore { store in
            try await store.withSnapshot { snapshot -> ([Value], Bool, Int) in
                let folders = try snapshot.folders()
                let scope = try Self.scopedFolderIDs(
                    folderArgument: folderArgument,
                    accountArgument: accountArgument,
                    in: folders
                )
                var request = TopoText.Note.FetchRequest(
                    folderIDs: scope,
                    includesRecentlyDeleted: false,
                    limit: TopoText.Note.FetchRequest.maximumLimit,
                    scanLimit: TopoText.Note.FetchRequest.maximumScanLimit
                )
                var entries: [Value] = []
                var seen: Set<String> = []
                var unreadable: [TopoText.Note.ID] = []
                var truncated = false
                for pageIndex in 0 ..< NoteStatistics.pageLimit {
                    let result = try snapshot.search(request)
                    for note in result.notes {
                        let content: TopoText.Note.Content
                        do {
                            content = try snapshot.content(for: note.id)
                        } catch {
                            if !unreadable.contains(note.id) {
                                unreadable.append(note.id)
                            }
                            continue
                        }
                        let folder = note.folderID.flatMap { id in folders.first { $0.id == id } }
                        var noteEntries = noteLinkEntries(
                            in: content,
                            noteIdentifier: note.id.description,
                            includeInlineLinks: includeInline
                        )
                        noteEntries = self.enrichNoteLinkTitles(noteEntries, in: snapshot)
                        for entry in noteEntries {
                            guard var object = entry.objectValue else { continue }
                            let key =
                                "\(object["kind"]?.stringValue ?? "")|\(object["url"]?.stringValue ?? "")"
                                + "|\(object["title"]?.stringValue ?? "")|\(note.id.description)"
                            guard seen.insert(key).inserted else { continue }
                            object["noteTitle"] = .string(note.title.isEmpty ? "New Note" : note.title)
                            if let folderName = folder?.name {
                                object["folder"] = .string(folderName)
                            }
                            if let account = folder?.account {
                                object["account"] = .string(account.name ?? "iCloud")
                                object["accountIdentifier"] = .string(account.id.description)
                            } else {
                                object["account"] = .string("iCloud")
                            }
                            if let creationDate = note.creationDate {
                                object["created"] = .string(creationDate.formatted(.iso8601))
                            }
                            entries.append(.object(object))
                        }
                    }
                    guard let next = result.nextCursor else { break }
                    if pageIndex == NoteStatistics.pageLimit - 1 { truncated = true }
                    request.cursor = next
                }
                return (entries, truncated, unreadable.count)
            }
        }

        var list: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Note Links",
            "numberOfItems": .int(entries.count),
            "itemListElement": .array(entries),
        ]
        var caveats: [String] = []
        if truncated {
            caveats.append(
                "The listing stopped after \(NoteStatistics.pageLimit * TopoText.Note.FetchRequest.maximumLimit) notes, "
                    + "so a larger library has more links. Narrow it with folder or account."
            )
        }
        if unreadableCount > 0 {
            caveats.append(
                "The contents of \(unreadableCount) notes could not be read, so their links are missing."
            )
        }
        if !caveats.isEmpty {
            list["description"] = .string(caveats.joined(separator: " "))
        }
        return .object(list)
    }

    /// The structured-query branch of `notes_fetch`: candidates newest first from one snapshot,
    /// each read into a `BooleanNoteView` and kept only when the query matches, as the engine's
    /// `notes_search` examines them up to its scan limit.
    private func structuredFetchResult(
        query: BooleanNoteQuery,
        limit: Int,
        scanLimit: Int,
        folderArgument: String?,
        accountArgument: String?,
        includesRecentlyDeleted: Bool
    ) async throws -> Value {
        let sharedNoteIDs: Set<String>
        let quickNoteIDs: Set<String>
        if query.usesField("shared") {
            sharedNoteIDs = try await self.sharedNoteUUIDs()
        } else {
            sharedNoteIDs = []
        }
        if query.usesField("quicknote") {
            quickNoteIDs = try await self.quickNoteUUIDs()
        } else {
            quickNoteIDs = []
        }
        typealias MatchedNote = (note: TopoText.Note, traits: NoteTraits?)
        let (matched, folders, tagsByID, linksByID, scanned, stopReason, unreadableIDs) =
            try await self.withStore { store in
                try await store.withSnapshot {
                    snapshot -> (
                        [MatchedNote],
                        [TopoText.Folder],
                        [TopoText.Note.ID: [TopoText.Note.Tag]],
                        [TopoText.Note.ID: [TopoText.Note.Link]],
                        Int,
                        String,
                        [TopoText.Note.ID]
                    ) in
                    let folders = try snapshot.folders()
                    let scope = try Self.scopedFolderIDs(
                        folderArgument: folderArgument,
                        accountArgument: accountArgument,
                        in: folders
                    )
                    var request = TopoText.Note.FetchRequest(
                        folderIDs: scope,
                        includesRecentlyDeleted: includesRecentlyDeleted,
                        limit: TopoText.Note.FetchRequest.maximumLimit,
                        scanLimit: TopoText.Note.FetchRequest.maximumScanLimit
                    )
                    var matched: [MatchedNote] = []
                    var tagsByID: [TopoText.Note.ID: [TopoText.Note.Tag]] = [:]
                    var linksByID: [TopoText.Note.ID: [TopoText.Note.Link]] = [:]
                    var unreadableIDs: [TopoText.Note.ID] = []
                    var scanned = 0
                    var stopReason = "scan_limit"
                    while scanned < scanLimit {
                        request.limit = min(TopoText.Note.FetchRequest.maximumLimit, scanLimit - scanned)
                        let result = try snapshot.search(request)
                        scanned += result.scannedNoteCount > 0 ? result.scannedNoteCount : result.notes.count
                        let pageTags = try readIfSupported {
                            try snapshot.tags(for: result.notes.map(\.id))
                        }
                        if query.usesField("tag"), pageTags == nil {
                            throw NoteTagsUnavailableError()
                        }
                        tagsByID.merge(pageTags ?? [:]) { $1 }
                        let pageLinks =
                            try readIfSupported {
                                try snapshot.links(from: result.notes.map(\.id))
                            } ?? [:]
                        linksByID.merge(pageLinks) { $1 }
                        for note in result.notes {
                            if matched.count >= limit { break }
                            let folder = note.folderID.flatMap { id in
                                folders.first { $0.id == id }
                            }
                            var view = BooleanNoteView()
                            view.title = note.title
                            view.folder = folder?.name ?? ""
                            view.folderIdentifier = note.folderID?.description ?? ""
                            view.account = folder?.account?.name ?? "iCloud"
                            view.accountIdentifier = folder?.account?.id.description ?? ""
                            view.tags = (pageTags?[note.id] ?? []).map(\.text)
                            view.pinned = note.isPinned
                            view.locked = note.isLocked
                            view.shared = sharedNoteIDs.contains(note.id.description.uppercased())
                            view.quicknote = quickNoteIDs.contains(note.id.description.uppercased())
                            view.created = note.creationDate
                            view.modified = note.modificationDate
                            var matchedTraits: NoteTraits?
                            var content: TopoText.Note.Content?
                            do {
                                content = try snapshot.content(for: note.id)
                            } catch {
                                if !unreadableIDs.contains(note.id) {
                                    unreadableIDs.append(note.id)
                                }
                            }
                            if let content {
                                let traits = NoteTraits(content: content)
                                matchedTraits = traits
                                view.body = NoteSearchTexts(content: content).text
                                view.words = traits.wordCount
                                view.hasChecklist = traits.features.contains(.checklist)
                                let counts = checklistCounts(in: content)
                                view.checklistDone = counts.total > 0 && counts.done == counts.total
                                view.checklistOpen = counts.total > counts.done
                                view.hasAttachment = traits.features.contains(.attachment)
                                view.hasDrawing = traits.features.contains(.drawing)
                                var hasLink =
                                    traits.features.contains(.link) || !traits.links.isEmpty
                                    || !(pageLinks[note.id] ?? []).isEmpty
                                var seenAttachments: Set<TopoText.Note.Attachment.ID> = []
                                for paragraph in content.paragraphs {
                                    for run in paragraph.runs {
                                        guard let attachment = run.attachment else { continue }
                                        if attachment.kind == .noteLink { hasLink = true }
                                        guard !attachment.kind.isInline,
                                            seenAttachments.insert(attachment.id).inserted
                                        else { continue }
                                        view.hasAttachment = true
                                        if attachment.kind == .drawing {
                                            view.hasDrawing = true
                                        }
                                        view.attachmentKinds.insert(
                                            attachmentFacetKind(forUTI: attachment.typeIdentifier)
                                        )
                                    }
                                }
                                view.hasLink = hasLink
                            }
                            if query.evaluate(view: view) {
                                matched.append((note, matchedTraits))
                            }
                        }
                        if matched.count >= limit {
                            stopReason = result.nextCursor == nil ? "complete" : "result_limit"
                            break
                        }
                        guard let next = result.nextCursor else {
                            stopReason = "complete"
                            break
                        }
                        request.cursor = next
                    }
                    return (matched, folders, tagsByID, linksByID, scanned, stopReason, unreadableIDs)
                }
            }

        var list: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "name": "Notes",
            "numberOfItems": .int(matched.count),
            "itemListElement": .array(
                matched.map { entry in
                    var object = entry.note.properties(
                        in: folders,
                        tags: tagsByID,
                        links: linksByID
                    )
                    if let traits = entry.traits {
                        object.merge(traits.properties) { current, _ in current }
                    }
                    return .object(object)
                }
            ),
        ]
        var caveats: [String] = []
        if !unreadableIDs.isEmpty {
            list["unreadableNoteIDs"] = .array(unreadableIDs.map { .string($0.description) })
            caveats.append(
                "The contents of \(unreadableIDs.count) examined notes could not be read, "
                    + "so text, words:, checklist:, and has: conditions were treated as not matching for them."
            )
        }
        if stopReason != "complete" {
            caveats.append(
                "The structured search examined \(scanned) candidates without finishing (\(stopReason)), "
                    + "so unexamined notes may match. Increase scanLimit or limit."
            )
        }
        if !caveats.isEmpty {
            list["description"] = .string(caveats.joined(separator: " "))
        }
        return await self.withScriptIdentifiers(.object(list))
    }

    private func statisticsResult(includingSync: Bool = false) async throws -> Value {
        try self.checkDatabaseAccess()
        let statistics = try await self.withStore { store in
            try await store.withSnapshot { snapshot in
                let folders = try snapshot.folders()
                var statistics = NoteStatistics()
                var request = TopoText.Note.FetchRequest(
                    includesRecentlyDeleted: true,
                    limit: TopoText.Note.FetchRequest.maximumLimit
                )
                for _ in 0 ..< NoteStatistics.pageLimit {
                    let result = try snapshot.search(request)
                    for note in result.notes {
                        let account = folders.first { $0.id == note.folderID }?.account
                        statistics.add(
                            isPinned: note.isPinned,
                            isLocked: note.isLocked,
                            isRecentlyDeleted: note.isRecentlyDeleted,
                            account: account?.name ?? account?.id.description,
                            modificationDate: note.modificationDate
                        )
                    }
                    guard let next = result.nextCursor else { return statistics }
                    request.cursor = next
                }
                statistics.isTruncated = true
                return statistics
            }
        }
        guard includingSync, case .object(var object) = statistics.value else { return statistics.value }
        object["syncStatus"] = await syncStatusValue()
        return .object(object)
    }

    /// The upload summary of `notes_stats`, or the reason it is unavailable. It never fails the statistics.
    /// Alongside the per-account counts it carries the Notes engine `sync-status` fields
    /// (`state`, `pendingUpload`, `unclassifiedCloudStates`, `recentLocalActivity`,
    /// `secondsSinceLocalChange`, `warnings`), derived from the same totals and the
    /// database files' modification times, so a client that read those fields from the
    /// engine reads them here. `unclassifiedCloudStates` counts the notes whose upload
    /// state could not be read, which is what the bridge's `unknown` counts.
    private func syncStatusValue() async -> Value {
        do {
            let status = try await NotesPrivate.syncStatus()
            var value = try NotesPrivateArguments.value(status)
            guard case .object(var object) = value else { return value }
            let total = status["total"] as? [String: Int]
            let seconds = try? await databaseActivitySeconds()
            object.merge(Self.alignedSyncFields(total: total, secondsSinceLocalChange: seconds)) { current, _ in
                current
            }
            value = .object(object)
            return value
        } catch {
            return .object([
                "available": false,
                "reason": .string(error.localizedDescription),
            ])
        }
    }

    /// Seconds since the Notes database (or its WAL) last changed, or nil when it can't be read.
    private func databaseActivitySeconds() async throws -> Double {
        try await withNotesFolder { folder in
            let database = folder.appendingPathComponent(NotesIDTable.databaseFileName)
            let wal = URL(fileURLWithPath: database.path + "-wal")
            let modified = [database, wal].compactMap {
                (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            }
            guard let latest = modified.max() else { throw ArgumentError.invalid("unreadable database dates") }
            return max(0, Date().timeIntervalSince(latest))
        }
    }

    /// The engine `sync-status` fields over a `syncStatus()` total. Pure, so tests can
    /// check the alignment without a database or the bridge.
    static func alignedSyncFields(total: [String: Int]?, secondsSinceLocalChange: Double?) -> [String: Value] {
        let pending = total?["uploadPending"] ?? 0
        let unclassified = total?["unknown"] ?? 0
        let recent = secondsSinceLocalChange.map { $0 < 5 }
        let state: String
        if pending > 0 {
            state = "pending"
        } else if unclassified > 0 {
            state = "unknown"
        } else if recent == true {
            state = "local_activity"
        } else if recent == false {
            state = "no_pending_observed"
        } else {
            state = "unknown"
        }
        var warnings: [Value] = []
        if pending > 0 {
            warnings.append(.string("\(pending) notes have changes pending upload."))
        }
        if unclassified > 0 {
            warnings.append(.string("\(unclassified) notes' upload state could not be read."))
        }
        if secondsSinceLocalChange == nil {
            warnings.append(.string("Local database activity could not be inspected."))
        }
        var fields: [String: Value] = [
            "available": .bool(true),
            "status": .string("ok"),
            "state": .string(state),
            "pendingUpload": .int(pending),
            "unclassifiedCloudStates": .int(unclassified),
            "uploadVerified": .bool(false),
            "downloadVerified": .bool(false),
            "warnings": .array(warnings),
        ]
        if let secondsSinceLocalChange {
            fields["secondsSinceLocalChange"] = .double((secondsSinceLocalChange * 1000).rounded() / 1000)
            fields["recentLocalActivity"] = .bool(secondsSinceLocalChange < 5)
        } else {
            fields["secondsSinceLocalChange"] = .null
            fields["recentLocalActivity"] = .null
        }
        return fields
    }

    // MARK: - Arguments and Search

    /// Where the query matched in the notes of one `notes_fetch` page.
    struct NoteMatches: Sendable {
        var fields: [TopoText.Note.ID: [NoteMatchField]] = [:]
        /// How many returned notes had no readable contents to check.
        var uncheckedCount = 0
    }

    /// The most notes whose contents one `notes_fetch` call reads to apply a filter,
    /// which bounds the time of a call whose filters match few notes.
    static let contentReadLimit = 500
    /// The most notes one `notes_fetch` call scans to apply metadata filters,
    /// bounding large stores. The budget counts every note the search examined,
    /// including notes that matched no text query.
    static let metadataScanLimit = 2_000

    /// Returns a date argument as a start or end of a range.
    private func dateArgument(_ name: String, in arguments: [String: Value], isEnd: Bool) throws -> Date? {
        guard let string = try argument(name, in: arguments, as: \.stringValue) else { return nil }
        guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: string) else {
            throw ArgumentError.invalid("\(name) must be an ISO 8601 date")
        }
        return isEnd
            ? Calendar.current.normalizedEndDate(from: parsed.date, isDateOnly: parsed.isDateOnly)
            : Calendar.current.normalizedStartDate(from: parsed.date, isDateOnly: parsed.isDateOnly)
    }

    private func noteFilter(from arguments: [String: Value]) throws -> NoteFilter {
        var filter = NoteFilter()
        if let tags = try argument("tag", in: arguments, as: \.arrayValue) {
            filter.tags = try tags.map {
                guard let tag = $0.stringValue.flatMap(NoteFilter.normalizedTag) else {
                    throw ArgumentError.invalid("tag must be a list of tag names")
                }
                return tag
            }
        }
        if let features = try argument("has", in: arguments, as: \.arrayValue) {
            filter.features = Set(
                try features.map {
                    guard let feature = $0.stringValue.flatMap(NoteFeature.init(rawValue:)) else {
                        throw ArgumentError.invalid(
                            "has must be a list of: \(NoteFeature.allCases.map(\.rawValue).joined(separator: ", "))"
                        )
                    }
                    return feature
                }
            )
        }
        filter.isPinned = try argument("pinned", in: arguments, as: \.boolValue)
        filter.isLocked = try argument("locked", in: arguments, as: \.boolValue)
        filter.isShared = try argument("shared", in: arguments, as: \.boolValue)
        filter.isQuickNote = try argument("quickNote", in: arguments, as: \.boolValue)
        filter.minimumWords = try argument("minWords", in: arguments, as: \.intValue)
        filter.maximumWords = try argument("maxWords", in: arguments, as: \.intValue)
        if let minimum = filter.minimumWords, let maximum = filter.maximumWords, minimum > maximum {
            throw ArgumentError.invalid("minWords must not be more than maxWords")
        }
        if filter.minimumWords.map({ $0 < 0 }) ?? false || filter.maximumWords.map({ $0 < 0 }) ?? false {
            throw ArgumentError.invalid("minWords and maxWords must not be negative")
        }
        filter.createdStart = try dateArgument("createdStart", in: arguments, isEnd: false)
        filter.createdEnd = try dateArgument("createdEnd", in: arguments, isEnd: true)
        if let start = filter.createdStart, let end = filter.createdEnd, start >= end {
            throw ArgumentError.invalid("createdStart must be before createdEnd")
        }
        return filter
    }

    /// Returns an optional argument, or throws if it is present with the wrong type.
    private func argument<T>(
        _ name: String,
        in arguments: [String: Value],
        as transform: (Value) -> T?
    ) throws -> T? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let result = transform(value) else {
            throw ArgumentError.invalid("\(name) has the wrong type")
        }
        return result
    }

    /// One argument under any of its spellings (camelCase and the engine's
    /// snake_case): both given and disagreeing refuses instead of silently
    /// taking the first, so a client-set default beside an agent-set value
    /// can never pick the wrong note, attachment, or cap.
    private func aliasedArgument<T: Equatable>(
        _ names: [String],
        in arguments: [String: Value],
        as transform: (Value) -> T?
    ) throws -> T? {
        var agreed: T?
        for name in names {
            guard let value = try argument(name, in: arguments, as: transform) else { continue }
            if let agreed, agreed != value {
                throw ArgumentError.invalid("Pass \(names.joined(separator: " or ")), not both.")
            }
            agreed = value
        }
        return agreed
    }

    private var canAccessDatabaseAtDefaultPath: Bool {
        if let notesDirectoryOverride {
            return FileManager.default.isReadableFile(
                atPath: notesDirectoryOverride.appendingPathComponent(notesDatabaseName).path
            )
        }
        return FileManager.default.isReadableFile(atPath: notesDatabasePath)
    }

    private var canAccessDatabaseUsingBookmark: Bool {
        do {
            let url = try resolveBookmarkedContainer()
            return try withSecurityScopedAccess(url) { _ in
                FileManager.default.isReadableFile(atPath: databaseURL(in: url).path)
            }
        } catch {
            log.error("Error accessing Notes database with bookmark: \(error.localizedDescription)")
            return false
        }
    }

    private func databaseURL(in directory: URL) -> URL {
        return directory.appendingPathComponent(notesDatabaseName)
    }

    private func resolveBookmarkedContainer() throws -> URL {
        guard
            let bookmarkData = UserDefaults.standard.data(forKey: notesContainerBookmarkKey)
        else {
            throw DatabaseAccessError.noBookmarkFound
        }

        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        if isStale {
            // A stale bookmark still resolves, but it must be recreated and stored again.
            // If that fails, this resolution still works, so keep it and retry next time.
            log.debug("Renewing the stale Notes folder bookmark")
            do {
                try withSecurityScopedAccess(url, storeBookmark)
            } catch {
                log.error("Failed to renew the Notes folder bookmark: \(error.localizedDescription)")
            }
        }
        return url
    }

    private func withSecurityScopedAccess<T>(_ url: URL, _ operation: (URL) throws -> T) throws -> T {
        guard url.startAccessingSecurityScopedResource() else {
            log.error("Failed to start accessing security-scoped resource")
            throw DatabaseAccessError.securityScopeAccessFailed
        }
        defer { url.stopAccessingSecurityScopedResource() }
        return try operation(url)
    }

    /// Runs an operation on the store inside the grant for the bookmarked folder,
    /// or for the database at the default path when nothing is bookmarked.
    ///
    /// The bookmark comes first whenever one exists: while another call holds the grant,
    /// the default path is readable too, but it stops being readable when that call ends,
    /// so each call holds a grant of its own.
    /// A bookmark that no longer resolves grants nothing, so no call can hold its grant;
    /// if the default path is readable then, as with Full Disk Access, it's used instead.
    /// Errors from TopoText are rethrown as `StoreError`, which describes them for the client.
    func withStore<T>(_ operation: (TopoText.Store) async throws -> T) async throws -> T {
        do {
            return try await withNotesFolder { directory in
                try await operation(TopoText.Store(root: directory, configuration: notesStoreConfiguration))
            }
        } catch let error as TopoText.NotesError {
            throw StoreError(underlying: error)
        } catch let error as TopoText.Note.FetchRequest.ValidationError {
            throw StoreError(underlying: error)
        }
    }

    /// Runs an operation on the Notes folder inside the grant for it, described at `withStore`.
    func withNotesFolder<T>(_ operation: (URL) async throws -> T) async throws -> T {
        if let notesDirectoryOverride {
            return try await operation(notesDirectoryOverride)
        }
        guard UserDefaults.standard.data(forKey: notesContainerBookmarkKey) != nil else {
            return try await operation(notesContainerURL)
        }

        let directory: URL
        do {
            directory = try resolveBookmarkedContainer()
        } catch let error where canAccessDatabaseAtDefaultPath {
            log.error(
                "Using the Notes database at the default path because the stored bookmark doesn't resolve: \(error.localizedDescription)"
            )
            return try await operation(notesContainerURL)
        }

        // The grant must stay open until the operation returns:
        // SQLite opens the write-ahead log lazily on the first statement.
        guard directory.startAccessingSecurityScopedResource() else {
            log.error("Failed to start accessing security-scoped resource")
            throw DatabaseAccessError.securityScopeAccessFailed
        }
        defer { directory.stopAccessingSecurityScopedResource() }
        return try await operation(directory)
    }

    // MARK: - Errors

    // The server reports a tool's error by interpolating it,
    // so each error type describes itself with its readable message.
    private enum DatabaseAccessError: LocalizedError, CustomStringConvertible {
        case noBookmarkFound
        case securityScopeAccessFailed
        case userDeclinedAccess
        case invalidFolderSelected
        case accessNotGranted
        case grantUnusable

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch self {
            case .noBookmarkFound:
                return "No stored bookmark found for Notes database access"
            case .securityScopeAccessFailed:
                return "Failed to access security-scoped resource"
            case .userDeclinedAccess:
                return "User declined to grant access to the Notes database"
            case .accessNotGranted:
                return
                    "The Notes folder (~/Library/Group Containers/group.com.apple.notes) has not been granted; switch Notes off and on in the iMCP+ menu and select it when asked"
            case .grantUnusable:
                return
                    "Could not read the Notes database through the stored grant; switch Notes off and on in the iMCP+ menu to grant the Notes folder again"
            case .invalidFolderSelected:
                return
                    "Notes database access denied or the selection is not the group.com.apple.notes folder"
            }
        }
    }

    private enum ArgumentError: LocalizedError, CustomStringConvertible {
        case invalid(String)

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch self {
            case .invalid(let message):
                return "Invalid argument: \(message)"
            }
        }
    }

    /// An error from TopoText, with a description for the client.
    /// TopoText's errors conform only to `LocalizedError`,
    /// so interpolating one would show its case name instead of its message.
    private struct StoreError: LocalizedError, CustomStringConvertible {
        let underlying: any Swift.Error

        var description: String { localizedDescription }

        var errorDescription: String? {
            switch underlying {
            case TopoText.NotesError.storeNotFound:
                return
                    "The Notes folder has no Notes database; switch Notes off and on in the iMCP+ menu and select the group.com.apple.notes folder"
            case TopoText.NotesError.storeNotReadable:
                return
                    "The Notes database or its write-ahead log files cannot be read; switch Notes off and on in the iMCP+ menu to grant the Notes folder again"
            case TopoText.NotesError.timedOut:
                return
                    "Reading the Notes database stopped at its time limit, so it isn't held open while Notes is busy. Try again, or narrow the search with a folder, dates, or other filters"
            case is TopoText.Note.FetchRequest.ValidationError:
                return "Invalid argument: \(underlying.localizedDescription)"
            default:
                return underlying.localizedDescription
            }
        }
    }

    // MARK: - UI

    @MainActor
    private func showDatabaseAccessAlert() async throws -> Bool {
        guard !ToolCallContext.isClientCall else { return false }
        let alert = NSAlert()
        alert.messageText = "Notes Database Access Required"
        alert.informativeText = """
            To read your notes, iMCP needs access to the folder where the Notes app keeps them: \
            the database and the log that recent edits are written to first.

            Next, select the "group.com.apple.notes" folder and click "Grant Access".
            """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")

        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Returns the selected folder, or nil when the user dismisses the panel.
    @MainActor
    private func showFolderPicker() async throws -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message =
            "Please select your Notes folder (~/Library/Group Containers/group.com.apple.notes)"
        openPanel.prompt = "Grant Access"
        openPanel.directoryURL = notesContainerURL.deletingLastPathComponent()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.showsHiddenFiles = true

        guard openPanel.runModal() == .OK, let url = openPanel.url else {
            return nil
        }
        guard isNotesContainer(url) else {
            throw DatabaseAccessError.invalidFolderSelected
        }

        return url
    }

    private func storeBookmark(for url: URL) throws {
        let bookmarkData = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmarkData, forKey: notesContainerBookmarkKey)
        log.debug("Successfully created and stored bookmark")
    }

    private func isNotesContainer(_ url: URL) -> Bool {
        return url.lastPathComponent == "group.com.apple.notes"
    }

    // NSOpenSavePanelDelegate method to constrain the selection to the Notes folder
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let shouldEnable = isNotesContainer(url)
        log.debug(
            "File selection panel: \(shouldEnable ? "enabling" : "disabling") URL: \(url.path)"
        )
        return shouldEnable
    }
}

// MARK: -

extension NotesService {
    /// The folders `argument` names. Every folder with the identifier or exact name counts, as it always has
    /// (the same name in two accounts is two folders). When none does, a path such as "Personal/Tattoos" or a
    /// name without its leading emoji ("Links" for "🔖 Links") is looked for, and several matches are refused.
    fileprivate static func folderIDs(matching argument: String, in folders: [TopoText.Folder]) throws
        -> Set<TopoText.Folder.ID>
    {
        let exact = folders.filter { $0.matches(argument) }
        if !exact.isEmpty { return Set(exact.map(\.id)) }
        let entries = folders.map {
            NotesFolderResolver.Entry(id: $0.id.description, name: $0.name, parentID: $0.parentID?.description ?? "")
        }
        let parts = argument.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        do {
            let found = try NotesFolderResolver.resolve(parts, in: entries)
            if let folder = folders.first(where: { $0.id.description == found.id }) { return [folder.id] }
        } catch NotesFolderResolver.Failure.ambiguous(let candidates) {
            throw ArgumentError.invalid(
                "\"\(argument)\" matches more than one folder: \(candidates.joined(separator: ", ")); give the full path or the folder's id"
            )
        } catch {}
        throw ArgumentError.invalid(
            "no folder is named or identified by \"\(argument)\"; use notes_folders to list them"
        )
    }

    /// The folders of the account `argument` names, by identifier or exact name.
    fileprivate static func accountFolderIDs(matching argument: String, in folders: [TopoText.Folder]) throws
        -> Set<TopoText.Folder.ID>
    {
        let text = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        let exact = folders.filter { folder in
            guard let account = folder.account else { return false }
            return account.id.description.compare(text, options: .caseInsensitive) == .orderedSame
                || (account.name?.compare(text, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame)
        }
        guard !exact.isEmpty else {
            throw ArgumentError.invalid(
                "no account is named or identified by \"\(text)\"; use notes_accounts to list them"
            )
        }
        return Set(exact.map(\.id))
    }
}

extension TopoText.Folder {
    /// Whether the folder has the given identifier or name (ignoring case and diacritics).
    fileprivate func matches(_ nameOrIdentifier: String) -> Bool {
        let argument = nameOrIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.description.compare(argument, options: .caseInsensitive) == .orderedSame
            || name.compare(argument, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    /// The folder as a JSON object for tool output.
    fileprivate func value(in folders: [TopoText.Folder]) -> Value {
        var object: [String: Value] = [
            "@id": .string(id.description),
            "name": .string(name),
            "numberOfItems": .int(noteCount),
        ]
        if let path = folderPath(
            of: id,
            in: folders.map { FolderNode(id: $0.id, name: $0.name, parentID: $0.parentID) }
        ) {
            // Every folder has a path, which tells nested folders with the same name apart and names a folder to the tools that take one.
            object["path"] = .string(path)
        }
        if let accountName = account?.name {
            object["account"] = .string(accountName)
        }
        if let parentID, let parent = folders.first(where: { $0.id == parentID }) {
            object["parentFolder"] = [
                "@id": .string(parent.id.description),
                "name": .string(parent.name),
            ]
        }
        if isRecentlyDeleted {
            object["isRecentlyDeleted"] = true
        }
        return .object(object)
    }
}

extension TopoText.Note {
    /// The note's metadata as the properties of a JSON object for tool output.
    fileprivate func properties(
        in folders: [TopoText.Folder],
        tags: [TopoText.Note.ID: [TopoText.Note.Tag]],
        links: [TopoText.Note.ID: [TopoText.Note.Link]]
    ) -> [String: Value] {
        var object = properties(in: folders)
        object.merge(inlineProperties(tags: tags[id] ?? [], links: links[id] ?? [], others: [:])) { $1 }
        return object
    }

    /// The note's metadata as the properties of a JSON object for tool output.
    fileprivate func properties(in folders: [TopoText.Folder]) -> [String: Value] {
        var object: [String: Value] = [
            "@id": .string(id.description),
            "name": .string(title.isEmpty ? "New Note" : title),
            "url": .string(noteURL(for: id)),
        ]
        if let snippet, !snippet.isEmpty {
            object["abstract"] = .string(snippet)
        }
        if let creationDate {
            object["dateCreated"] = .string(creationDate.formatted(.iso8601))
        }
        if let modificationDate {
            object["dateModified"] = .string(modificationDate.formatted(.iso8601))
        }
        if let folderID, let folder = folders.first(where: { $0.id == folderID }) {
            var isPartOf: [String: Value] = [
                "@id": .string(folder.id.description),
                "name": .string(folder.name),
            ]
            if let accountName = folder.account?.name {
                isPartOf["account"] = .string(accountName)
            }
            object["isPartOf"] = .object(isPartOf)
        }
        if isRecentlyDeleted {
            object["isRecentlyDeleted"] = true
        }
        if isPinned {
            object["isPinned"] = true
        }
        if isLocked {
            object["isLocked"] = true
        }
        return object
    }
}

extension TopoText.Note {
    /// A note's tags and links to other notes as properties of a JSON object for tool output.
    /// - Parameter others: What lookups found of the notes at the other ends of the links, by identifier;
    ///   a note that isn't in it is unknown.
    fileprivate func inlineProperties(
        tags: [TopoText.Note.Tag],
        links: [TopoText.Note.Link],
        others: [TopoText.Note.ID: LinkedNote]
    ) -> [String: Value] {
        var object: [String: Value] = [:]
        if !tags.isEmpty {
            object["keywords"] = keywordValues(tags)
        }
        if !links.isEmpty {
            object["linkedNotes"] = .array(
                links.map { linkValue($0, direction: .outgoing, other: others[$0.targetID] ?? .unknown) }
            )
        }
        return object
    }
}
