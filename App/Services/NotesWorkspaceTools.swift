import Foundation
import ImageIO
import TopoText

// `notes_query_workspace`, iMCP+'s native answer to the engine plugin's
// `notes_workspace_query` (notesctl/workspace.py in the bundled engine):
// bootstrap, smartCounts, list, detail, images, and mentions over the same
// read snapshot TopoText gives `notes_fetch`. The pure answers (counts,
// activity, smart-folder translation, view paging, mentions, image
// budgets) live in NotesWorkspace.swift; this file connects them to the
// database and shapes the rows. Where TopoText doesn't carry a fact the
// engine reads from its own columns (a note's has-checklist flag, a shared
// folder's stored share, an account's row key), the shorter native fact is
// used and the tool description says so.

extension NotesService {
    /// `notes_query_workspace`: the workspace reads (bootstrap, smart
    /// counts, view lists, one note's detail, batched images, mentions).
    var workspaceQueryTool: Tool {
        Tool(
            name: "notes_query_workspace",
            description:
                "Answer one workspace read about the Notes app: operation bootstrap (accounts, folders with row-key ids, tags, sidebar counts, and a 53-week activity grid), smartCounts (each smart folder's note count, or null when its stored rules can't be translated), list (one page for view all, pinned, today, week, checklists, attachments, folder, smart, tag, search, day, deleted, quick, locked, or shared; folder and smart take folderId, the row-key id from bootstrap; smart lists what the smart folder's rules match), detail (one note by identifier: its UUID, scripting id, or row-key id, with blocks, outline, checklist items, tables, link cards, backlinks, and a revisionHint), images (batched attachment previews by identifier, at most 24, with omitted reasons), and mentions (notes and folders to link to, title prefix matches first). Counts for checklists and attachments read note contents, so locked notes' contents are not counted. This is iMCP+'s own answer to the Notes engine's notes_workspace_query tool, which it replaces.",
            inputSchema: .object(
                properties: [
                    "operation": .string(
                        description: "Which workspace read to answer",
                        enum: ["bootstrap", "smartCounts", "list", "detail", "images", "mentions"].map {
                            .string($0)
                        }
                    ),
                    "view": .string(
                        description: "For list: the sidebar view to page through",
                        enum: workspaceListViews.map { .string($0) }
                    ),
                    "folderId": .integer(
                        description:
                            "For list with view folder or smart: the folder's row-key id, as bootstrap returns it",
                        minimum: 0
                    ),
                    "tag": .string(
                        description: "For list with view tag: the tag name, with or without #",
                        maxLength: 256
                    ),
                    "query": .string(
                        description:
                            "For list with view search: a Boolean query in the Notes query syntax. For mentions: a title fragment",
                        maxLength: 4096
                    ),
                    "day": .string(description: "For list with view day: the day, YYYY-MM-DD", maxLength: 10),
                    "field": .string(
                        description: "For list with view day: which date the day selects",
                        enum: ["created", "modified"].map { .string($0) }
                    ),
                    "sort": .string(
                        description: "For list: the order (modified and created newest first, title A to Z)",
                        enum: ["modified", "created", "title"].map { .string($0) }
                    ),
                    "limit": .integer(description: "For list: the most rows to return", minimum: 1, maximum: 200),
                    "cursor": .string(description: "For list: the nextCursor of a previous page", maxLength: 512),
                    "identifier": .string(
                        description: "For detail: the note's UUID, scripting id, or row-key id",
                        maxLength: 128
                    ),
                    "identifiers": .array(
                        description: "For images: attachment identifiers, at most 24",
                        items: .string(maxLength: 128)
                    ),
                    "size": .string(
                        description: "For images: small previews (default) or the largest web image",
                        enum: ["small", "large"].map { .string($0) }
                    ),
                ],
                required: ["operation"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Query Notes Workspace",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.workspaceQueryResult(arguments)
        }
    }

    // MARK: - Dispatch and validation

    private func workspaceQueryResult(_ arguments: [String: Value]) async throws -> Value {
        let operation = try workspaceString("operation", in: arguments, maxLength: 32)
        guard let operation else {
            throw WorkspaceQueryError(code: "invalid_request", message: "operation is required")
        }
        let operationKeys: [String: Set<String>] = [
            "bootstrap": [],
            "smartCounts": [],
            "list": ["view", "folderId", "tag", "query", "day", "field", "sort", "limit", "cursor"],
            "detail": ["identifier"],
            "images": ["identifiers", "size"],
            "mentions": ["query"],
        ]
        guard let allowed = operationKeys[operation] else {
            let choices = operationKeys.keys.sorted().joined(separator: ", ")
            throw WorkspaceQueryError(
                code: "unknown_operation",
                message: "unknown workspace operation '\(operation)'; choose from \(choices)"
            )
        }
        let unknown = arguments.keys.filter { $0 != "operation" && !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw WorkspaceQueryError(
                code: "unknown_key",
                message: "\(operation) does not accept \(unknown.joined(separator: ", "))"
            )
        }
        try checkDatabaseAccess()
        switch operation {
        case "bootstrap":
            return try await workspaceBootstrap()
        case "smartCounts":
            return try await workspaceSmartCounts()
        case "list":
            return try await workspaceList(arguments)
        case "detail":
            return try await workspaceDetail(arguments)
        case "images":
            return try await workspaceImages(arguments)
        case "mentions":
            return try await workspaceMentions(arguments)
        default:
            throw WorkspaceQueryError(code: "unknown_operation", message: "unknown workspace operation")
        }
    }

    private func workspaceString(
        _ name: String,
        in arguments: [String: Value],
        maxLength: Int,
        choices: Set<String>? = nil
    ) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let text = value.stringValue, text.count <= maxLength, !text.contains("\0") else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "\(name) must be a string of at most \(maxLength) characters"
            )
        }
        if let choices, !choices.contains(text) {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "\(name) must be one of: \(choices.sorted().joined(separator: ", "))"
            )
        }
        return text
    }

    private func workspaceInt(
        _ name: String,
        in arguments: [String: Value],
        minimum: Int,
        maximum: Int,
        defaultValue: Int? = nil
    ) throws -> Int? {
        guard let value = arguments[name], !value.isNull else { return defaultValue }
        guard let number = value.intValue, (minimum ... maximum).contains(number) else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "\(name) must be an integer from \(minimum) to \(maximum)"
            )
        }
        return number
    }

    // MARK: - Loading one snapshot

    /// Every listed note's metadata from one snapshot (Recently Deleted
    /// included, newest first), its folders and smart folders, tag records,
    /// and whether the listing stopped at the scan cap.
    private struct WorkspaceLoad {
        var notes: [TopoText.Note] = []
        var folders: [TopoText.Folder] = []
        var smartFolders: [TopoText.SmartFolder] = []
        var accounts: [TopoText.Account] = []
        /// Tag names (without `#`) by uppercased note UUID.
        var tagsByID: [String: [String]] = [:]
        var truncated = false
    }

    private func workspaceLoad(in snapshot: TopoText.Store.Snapshot) throws -> WorkspaceLoad {
        var load = WorkspaceLoad()
        load.folders = try snapshot.folders()
        load.smartFolders = try snapshot.smartFolders()
        load.accounts = try snapshot.accounts()
        var request = TopoText.Note.FetchRequest(
            includesRecentlyDeleted: true,
            limit: TopoText.Note.FetchRequest.maximumLimit,
            scanLimit: TopoText.Note.FetchRequest.maximumScanLimit
        )
        for _ in 0 ..< NoteStatistics.pageLimit {
            let result = try snapshot.search(request)
            load.notes.append(contentsOf: result.notes)
            let ids = result.notes.map(\.id)
            if let tags = try readIfSupported({ try snapshot.tags(for: ids) }) {
                for (id, noteTags) in tags {
                    load.tagsByID[id.description.uppercased()] = noteTags.map {
                        String($0.text.drop(while: { $0 == "#" }))
                    }
                }
            }
            guard let next = result.nextCursor else { return load }
            if load.notes.count >= NoteStatistics.pageLimit * TopoText.Note.FetchRequest.maximumLimit {
                load.truncated = true
                return load
            }
            request.cursor = next
        }
        load.truncated = load.notes.count >= NoteStatistics.pageLimit * TopoText.Note.FetchRequest.maximumLimit
        return load
    }

    /// Row keys by uppercased UUID, for notes and folders, parsed from the
    /// scripting ids the mapper reports. Empty when the database can't be
    /// read for ids.
    private func workspacePrimaryKeys(forUUIDs uuids: [String]) async -> [String: Int] {
        var keys: [String: Int] = [:]
        for kind in [NotesIDKind.note, .folder] {
            guard let scripts = try? await databaseIDMapper.scriptIDs(forUUIDs: uuids, kind: kind) else { continue }
            for (uuid, script) in scripts {
                if let pk = workspacePrimaryKey(inScriptID: script) {
                    keys[uuid.uppercased()] = pk
                }
            }
        }
        return keys
    }

    /// The candidates for a load: metadata joined with folder and account
    /// names, row keys, tags, and (when `withTraits`) each active note's
    /// traits and checklist counts from its contents. Recently Deleted
    /// notes' contents are not read.
    private func workspaceCandidates(
        _ load: WorkspaceLoad,
        primaryKeys: [String: Int],
        sharedIDs: Set<String>,
        quickIDs: Set<String>,
        withTraits: Bool,
        in snapshot: TopoText.Store.Snapshot
    ) -> [WorkspaceCandidate] {
        load.notes.map { note in
            let folder = note.folderID.flatMap { id in load.folders.first { $0.id == id } }
            var candidate = WorkspaceCandidate(
                identifier: note.id.description,
                pk: primaryKeys[note.id.description.uppercased()],
                title: note.title,
                snippet: note.snippet,
                folderIdentifier: note.folderID?.description,
                folderID: note.folderID.flatMap { primaryKeys[$0.description.uppercased()] },
                folderName: folder?.name,
                accountName: folder?.account?.name,
                created: note.creationDate,
                modified: note.modificationDate,
                isPinned: note.isPinned,
                isLocked: note.isLocked,
                isRecentlyDeleted: note.isRecentlyDeleted,
                isShared: sharedIDs.contains(note.id.description.uppercased()),
                isQuick: quickIDs.contains(note.id.description.uppercased()),
                tags: load.tagsByID[note.id.description.uppercased()] ?? []
            )
            candidate.bodyKnown = !note.isLocked
            if withTraits, !note.isRecentlyDeleted {
                fillWorkspaceTraits(&candidate, noteID: note.id, in: snapshot)
            }
            return candidate
        }
    }

    /// Reads one note's contents into its candidate: checklist and
    /// attachment traits, counts, and preview. An unreadable note (locked)
    /// keeps `bodyKnown` false and no traits.
    private func fillWorkspaceTraits(
        _ candidate: inout WorkspaceCandidate,
        noteID: TopoText.Note.ID,
        in snapshot: TopoText.Store.Snapshot
    ) {
        guard let content = try? snapshot.content(for: noteID) else {
            candidate.bodyKnown = false
            return
        }
        candidate.bodyKnown = true
        let traits = NoteTraits(content: content)
        candidate.hasChecklist = traits.features.contains(.checklist)
        candidate.hasAttachment = traits.features.contains(.attachment)
        let counts = checklistCounts(in: content)
        candidate.checklistDone = counts.done
        candidate.checklistTotal = counts.total
        candidate.bodyPreview = content.plainText()
        candidate.attachmentCount = attachmentValues(in: content) { _ in nil }.values.count
    }

    /// The shared and Quick Note UUID sets, either `nil` when the database
    /// rows can't be read for it.
    private func workspaceSharedIDs() async -> Set<String>? {
        try? await sharedNoteUUIDs()
    }

    private func workspaceQuickIDs() async -> Set<String>? {
        try? await quickNoteUUIDs()
    }

    // MARK: - Bootstrap

    private func workspaceBootstrap() async throws -> Value {
        let sharedIDs = await workspaceSharedIDs()
        let quickIDs = await workspaceQuickIDs()
        let (load, keys) = try await workspaceLoadForQuery()
        let candidates = try await withStore { store in
            try await store.withSnapshot { snapshot in
                workspaceCandidates(
                    load,
                    primaryKeys: keys,
                    sharedIDs: sharedIDs ?? [],
                    quickIDs: quickIDs ?? [],
                    withTraits: true,
                    in: snapshot
                )
            }
        }
        var counts = workspaceCounts(candidates: candidates, today: Date())
        var caveats: [String] = []
        if sharedIDs == nil {
            counts.removeValue(forKey: "shared")
            caveats.append("Shared notes could not be read, so the shared count is omitted.")
        }
        if quickIDs == nil {
            counts.removeValue(forKey: "quick")
            caveats.append("Quick Notes could not be read, so the quick count is omitted.")
        }
        let activeDates = candidates.filter { !$0.isRecentlyDeleted }.map {
            (created: $0.created, modified: $0.modified)
        }
        let activity = workspaceActivity(dates: activeDates, today: Date())
        let folderValues = workspaceFolderValues(load: load, primaryKeys: keys, sharedIDs: sharedIDs)
        let tags: [Value] = workspaceTagCounts(load)
        var object: [String: Value] = [
            "accounts": .array(
                load.accounts.map { account in
                    .object([
                        "identifier": .string(account.id.description),
                        "name": .string(account.name ?? "iCloud"),
                    ])
                }.sorted { ($0.objectValue?["name"]?.stringValue ?? "") < ($1.objectValue?["name"]?.stringValue ?? "") }
            ),
            "folders": .array(folderValues),
            "tags": .array(tags),
            "counts": .object(counts),
            "activity": .object([
                "start": .string(workspaceDayString(activity.start)),
                "end": .string(workspaceDayString(activity.end)),
                "created": .array(activity.created.map { .int($0) }),
                "modified": .array(activity.modified.map { .int($0) }),
            ]),
            "generatedAt": .string(Date().formatted(.iso8601)),
        ]
        if load.truncated {
            caveats.append(
                "The listing stopped after \(load.notes.count) notes, so counts, tags, and activity cover only those."
            )
        }
        if !caveats.isEmpty { object["description"] = .string(caveats.joined(separator: " ")) }
        return .object(object)
    }

    private func workspaceTagCounts(_ load: WorkspaceLoad) -> [Value] {
        // Tag counts from the loaded tag records: notes per tag over the
        // active notes, as `notes_tags` counts them.
        var counts: [String: Int] = [:]
        var names: [String: String] = [:]
        for note in load.notes where !note.isRecentlyDeleted {
            for tag in load.tagsByID[note.id.description.uppercased()] ?? [] {
                let key = tag.lowercased()
                counts[key, default: 0] += 1
                if names[key] == nil { names[key] = tag }
            }
        }
        return counts.keys.sorted { (names[$0] ?? $0).lowercased() < (names[$1] ?? $1).lowercased() }.map { key in
            .object(["name": .string(names[key] ?? key), "count": .int(counts[key] ?? 0)])
        }
    }

    private func workspaceFolderValues(
        load: WorkspaceLoad,
        primaryKeys: [String: Int],
        sharedIDs: Set<String>?
    ) -> [Value] {
        let folderTuples = load.folders.map { (id: $0.id.description, parentID: $0.parentID?.description) }
        let sharedFolderIDs: Set<String> = {
            guard let sharedIDs else { return [] }
            let sharedNoteFolders = Set(
                load.notes.filter { sharedIDs.contains($0.id.description.uppercased()) }
                    .compactMap { $0.folderID?.description }
            )
            return workspaceSharedFolderIDs(folders: folderTuples, sharedNoteFolderIDs: sharedNoteFolders)
        }()
        struct Row {
            var folderType: Int
            var name: String
            var value: [String: Value]
        }
        var rows: [Row] = []
        let namesByID = Dictionary(load.folders.map { ($0.id.description, $0.name) }, uniquingKeysWith: { $1 })
        for folder in load.folders {
            var value: [String: Value] = [:]
            if let pk = primaryKeys[folder.id.description.uppercased()] { value["id"] = .int(pk) }
            value["identifier"] = .string(folder.id.description)
            value["name"] = .string(folder.name)
            value["kind"] = .string(folder.isRecentlyDeleted ? "trash" : "folder")
            value["folderType"] = .int(folder.isRecentlyDeleted ? 1 : 0)
            if let parentID = folder.parentID {
                if let pk = primaryKeys[parentID.description.uppercased()] { value["parentId"] = .int(pk) }
                value["parent"] = namesByID[parentID.description].map { .string($0) } ?? .null
                value["parentIdentifier"] = .string(parentID.description)
            } else {
                value["parentId"] = .null
                value["parent"] = .null
                value["parentIdentifier"] = .null
            }
            value["accountIdentifier"] = folder.account.map { .string($0.id.description) } ?? .null
            value["account"] = .string(folder.account?.name ?? "iCloud")
            value["noteCount"] = .int(folder.noteCount)
            value["path"] =
                folderPath(
                    of: folder.id,
                    in: load.folders.map {
                        FolderNode(
                            id: $0.id,
                            name: $0.name,
                            parentID: $0.parentID,
                            isRecentlyDeleted: $0.isRecentlyDeleted
                        )
                    }
                ).map { .string($0) } ?? .null
            value["isShared"] = .bool(sharedFolderIDs.contains(folder.id.description))
            rows.append(Row(folderType: folder.isRecentlyDeleted ? 1 : 0, name: folder.name, value: value))
        }
        for smart in load.smartFolders {
            var value: [String: Value] = [:]
            if let pk = primaryKeys[smart.id.description.uppercased()] { value["id"] = .int(pk) }
            value["identifier"] = .string(smart.id.description)
            value["name"] = .string(smart.name)
            value["kind"] = .string("smartFolder")
            value["folderType"] = .int(2)
            if let parentID = smart.parentID {
                if let pk = primaryKeys[parentID.description.uppercased()] { value["parentId"] = .int(pk) }
                value["parent"] = namesByID[parentID.description].map { .string($0) } ?? .null
                value["parentIdentifier"] = .string(parentID.description)
            } else {
                value["parentId"] = .null
                value["parent"] = .null
                value["parentIdentifier"] = .null
            }
            value["accountIdentifier"] = smart.account.map { .string($0.id.description) } ?? .null
            value["account"] = .string(smart.account?.name ?? "iCloud")
            value["noteCount"] = .null
            if let parsed = try? JSONDecoder().decode(Value.self, from: Data(smart.query.utf8)) {
                value["smartQuery"] = parsed
            } else {
                value["smartQuery"] = .string(smart.query)
            }
            value["match"] = .string(workspaceSmartMatch(queryText: smart.query))
            rows.append(Row(folderType: 2, name: smart.name, value: value))
        }
        return
            rows
            .sorted { ($0.folderType, $0.name.lowercased()) < ($1.folderType, $1.name.lowercased()) }
            .map { .object($0.value) }
    }

    /// The match word of a stored smart query (`all`, `any`, or `none`),
    /// by its outer clauses as the engine's decoder derives it.
    private func workspaceSmartMatch(queryText: String) -> String {
        guard let decoded = try? JSONDecoder().decode(Value.self, from: Data(queryText.utf8)),
            let type = decoded.objectValue?["type"]?.objectValue
        else { return "all" }
        var inner: [Value] = []
        if let clauses = type["and"]?.arrayValue {
            inner = clauses.filter { $0.objectValue?["deleted"] == nil }
        } else {
            inner = [.object(type)]
        }
        guard inner.count == 1, let clause = inner[0].objectValue else { return "all" }
        if clause["or"] != nil { return "any" }
        if let not = clause["not"]?.objectValue, not["or"] != nil { return "none" }
        return "all"
    }

    // MARK: - Smart counts

    private func workspaceSmartCounts() async throws -> Value {
        let (load, keys) = try await workspaceLoadForQuery()
        let accountNames = load.accounts.map { $0.name ?? "iCloud" }
        let namesByIdentifier = Dictionary(
            load.folders.map { ($0.id.description, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let folderNames = load.folders.map(\.name)
        // One entry per smart folder, in listed order; a folder whose
        // stored rules can't be translated or parsed counts as null.
        var planned: [(folderID: Int?, query: BooleanNoteQuery?)] = []
        for smart in load.smartFolders {
            let folderID = keys[smart.id.description.uppercased()]
            let parsed: BooleanNoteQuery?
            do {
                let text = try workspaceSmartFolderBooleanQuery(
                    queryText: smart.query,
                    accountName: smart.account?.name,
                    accountNames: accountNames,
                    folderNamesByIdentifier: namesByIdentifier,
                    folderNames: folderNames
                )
                parsed = try? parseBooleanNoteQuery(text)
            } catch {
                parsed = nil
            }
            planned.append((folderID, parsed))
        }
        let needsShared = planned.contains { $0.query?.usesField("shared") == true }
        let needsQuick = planned.contains { $0.query?.usesField("quicknote") == true }
        let sharedIDs = needsShared ? await workspaceSharedIDs() : []
        let quickIDs = needsQuick ? await workspaceQuickIDs() : []
        let candidates = try await withStore { store in
            try await store.withSnapshot { snapshot in
                var all = workspaceCandidates(
                    load,
                    primaryKeys: keys,
                    sharedIDs: sharedIDs ?? [],
                    quickIDs: quickIDs ?? [],
                    withTraits: false,
                    in: snapshot
                )
                let linksByID = workspaceLinksMap(in: snapshot, ids: all.map(\.identifier))
                for index in all.indices where !all[index].isRecentlyDeleted {
                    fillWorkspaceBooleanView(
                        &all[index],
                        load: load,
                        links: linksByID[all[index].identifier] ?? [],
                        in: snapshot
                    )
                }
                return all
            }
        }
        let active = candidates.filter { !$0.isRecentlyDeleted }
        let items: [Value] = planned.map { entry in
            var item: [String: Value] = [:]
            if let folderID = entry.folderID { item["folderId"] = .int(folderID) }
            guard !load.truncated, let query = entry.query,
                !(query.usesField("shared") && sharedIDs == nil),
                !(query.usesField("quicknote") && quickIDs == nil)
            else {
                item["count"] = .null
                return .object(item)
            }
            var count = 0
            for candidate in active {
                if let view = candidate.view, query.evaluate(view: view) { count += 1 }
            }
            item["count"] = .int(count)
            return .object(item)
        }
        return .object(["items": .array(items)])
    }

    /// Note links by identifier for a batch of notes, tolerating a database
    /// that can't supply them.
    private func workspaceLinksMap(
        in snapshot: TopoText.Store.Snapshot,
        ids: [String]
    ) -> [String: [TopoText.Note.Link]] {
        var result: [String: [TopoText.Note.Link]] = [:]
        let wanted = ids.compactMap { TopoText.Note.ID($0) }
        for chunkStart in stride(from: 0, to: wanted.count, by: 500) {
            let chunk = Array(wanted[chunkStart ..< min(chunkStart + 500, wanted.count)])
            guard let links = (try? readIfSupported({ try snapshot.links(from: chunk) })) ?? nil else { continue }
            for (id, noteLinks) in links {
                result[id.description] = noteLinks
            }
        }
        return result
    }

    /// Loads metadata and row keys for one query operation.
    private func workspaceLoadForQuery() async throws -> (load: WorkspaceLoad, keys: [String: Int]) {
        let load = try await withStore { store in
            try await store.withSnapshot { snapshot in
                try workspaceLoad(in: snapshot)
            }
        }
        let keys = await workspacePrimaryKeys(
            forUUIDs: load.notes.map(\.id.description) + load.folders.map(\.id.description)
                + load.smartFolders.map(\.id.description)
        )
        return (load, keys)
    }

    /// Builds the Boolean view of one candidate from its loaded tags and
    /// links, reading its contents when it has them, as the structured
    /// fetch builds its views.
    private func fillWorkspaceBooleanView(
        _ candidate: inout WorkspaceCandidate,
        load: WorkspaceLoad,
        links: [TopoText.Note.Link],
        in snapshot: TopoText.Store.Snapshot
    ) {
        guard let id = TopoText.Note.ID(candidate.identifier) else {
            candidate.view = BooleanNoteView()
            return
        }
        let folder = candidate.folderIdentifier.flatMap { folderID in
            load.folders.first { $0.id.description == folderID }
        }
        var view = BooleanNoteView()
        view.title = candidate.title
        view.folder = folder?.name ?? ""
        view.folderIdentifier = candidate.folderIdentifier ?? ""
        view.account = folder?.account?.name ?? "iCloud"
        view.accountIdentifier = folder?.account?.id.description ?? ""
        view.tags = candidate.tags.map { "#" + $0 }
        view.pinned = candidate.isPinned
        view.locked = candidate.isLocked
        view.shared = candidate.isShared
        view.quicknote = candidate.isQuick
        view.created = candidate.created
        view.modified = candidate.modified
        guard let content = try? snapshot.content(for: id) else {
            candidate.bodyKnown = false
            candidate.view = view
            return
        }
        candidate.bodyKnown = true
        let traits = NoteTraits(content: content)
        candidate.hasChecklist = traits.features.contains(.checklist)
        candidate.hasAttachment = traits.features.contains(.attachment)
        let counts = checklistCounts(in: content)
        candidate.checklistDone = counts.done
        candidate.checklistTotal = counts.total
        candidate.bodyPreview = content.plainText()
        candidate.attachmentCount = attachmentValues(in: content) { _ in nil }.values.count
        view.body = NoteSearchTexts(content: content).text
        view.words = traits.wordCount
        view.hasChecklist = traits.features.contains(.checklist)
        view.checklistDone = counts.total > 0 && counts.done == counts.total
        view.checklistOpen = counts.total > counts.done
        view.hasAttachment = traits.features.contains(.attachment)
        view.hasDrawing = traits.features.contains(.drawing)
        var hasLink = traits.features.contains(.link) || !traits.links.isEmpty || !links.isEmpty
        var seen: Set<TopoText.Note.Attachment.ID> = []
        for paragraph in content.paragraphs {
            for run in paragraph.runs {
                guard let attachment = run.attachment else { continue }
                if attachment.kind == .noteLink { hasLink = true }
                guard !attachment.kind.isInline, seen.insert(attachment.id).inserted else { continue }
                view.hasAttachment = true
                if attachment.kind == .drawing { view.hasDrawing = true }
                view.attachmentKinds.insert(attachmentFacetKind(forUTI: attachment.typeIdentifier))
            }
        }
        view.hasLink = hasLink
        candidate.view = view
    }

    // MARK: - List

    private func workspaceList(_ arguments: [String: Value]) async throws -> Value {
        guard let view = try workspaceString("view", in: arguments, maxLength: 32) else {
            throw WorkspaceQueryError(code: "invalid_request", message: "view is required")
        }
        guard workspaceListViews.contains(view) else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "view must be one of: \(workspaceListViews.sorted().joined(separator: ", "))"
            )
        }
        let viewKeys: [String: Set<String>] = [
            "folder": ["folderId"], "smart": ["folderId"], "tag": ["tag"], "search": ["query"],
            "day": ["day", "field"],
        ]
        var allowed: Set<String> = ["view", "sort", "limit", "cursor"]
        allowed.formUnion(viewKeys[view] ?? [])
        let irrelevant = arguments.keys.filter { $0 != "operation" && !allowed.contains($0) }.sorted()
        guard irrelevant.isEmpty else {
            throw WorkspaceQueryError(
                code: "unknown_key",
                message: "view \(view) does not use \(irrelevant.joined(separator: ", "))"
            )
        }
        let sort =
            try workspaceString(
                "sort",
                in: arguments,
                maxLength: 16,
                choices: ["modified", "created", "title"]
            ) ?? "modified"
        let limit = try workspaceInt("limit", in: arguments, minimum: 1, maximum: 200, defaultValue: 60) ?? 60
        let cursor = try workspaceString("cursor", in: arguments, maxLength: 512)
        let (load, keys) = try await workspaceLoadForQuery()
        // Resolve the view's scope over metadata first; contents are read
        // afterwards for the views and queries that need them.
        let sharedIDs = (view == "shared") ? await workspaceSharedIDs() : []
        let quickIDs = (view == "quick") ? await workspaceQuickIDs() : []
        if view == "shared", sharedIDs == nil {
            throw WorkspaceQueryError(
                code: "unavailable",
                message: "Shared notes could not be read from the Notes database."
            )
        }
        if view == "quick", quickIDs == nil {
            throw WorkspaceQueryError(
                code: "unavailable",
                message: "Quick Notes could not be read from the Notes database."
            )
        }
        return try await withStore { store in
            try await store.withSnapshot { snapshot -> Value in
                var candidates = workspaceCandidates(
                    load,
                    primaryKeys: keys,
                    sharedIDs: sharedIDs ?? [],
                    quickIDs: quickIDs ?? [],
                    withTraits: false,
                    in: snapshot
                )
                var queryText: String?
                var deleted = false
                let today = Date()
                let calendar = Calendar.current
                func active() -> [WorkspaceCandidate] { candidates.filter { !$0.isRecentlyDeleted } }
                switch view {
                case "folder", "smart":
                    guard
                        let folderID = try workspaceInt(
                            "folderId",
                            in: arguments,
                            minimum: 0,
                            maximum: 9_007_199_254_740_992
                        )
                    else {
                        throw WorkspaceQueryError(code: "invalid_request", message: "folderId is required")
                    }
                    // Row keys are unique across the store's rows, and the
                    // folder keys are looked up among folders only.
                    let folderRowsByUUID = Dictionary(
                        load.folders.map { ($0.id.description.uppercased(), $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let smartRowsByUUID = Dictionary(
                        load.smartFolders.map { ($0.id.description.uppercased(), $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let folderUUIDs = Set(folderRowsByUUID.keys).union(smartRowsByUUID.keys)
                    let resolvedUUID = keys.first {
                        $0.value == folderID && folderUUIDs.contains($0.key)
                    }?.key
                    if let resolvedUUID, let smart = smartRowsByUUID[resolvedUUID] {
                        queryText = try workspaceSmartFolderBooleanQuery(
                            queryText: smart.query,
                            accountName: smart.account?.name,
                            accountNames: load.accounts.map { $0.name ?? "iCloud" },
                            folderNamesByIdentifier: Dictionary(
                                load.folders.map { ($0.id.description, $0.name) },
                                uniquingKeysWith: { first, _ in first }
                            ),
                            folderNames: load.folders.map(\.name)
                        )
                        candidates = active()
                    } else if let resolvedUUID, let folder = folderRowsByUUID[resolvedUUID] {
                        if folder.isRecentlyDeleted {
                            guard view != "smart" else {
                                throw WorkspaceQueryError(
                                    code: "not_smart_folder",
                                    message: "Folder \(folderID) is not a smart folder"
                                )
                            }
                            deleted = true
                            candidates = candidates.filter {
                                $0.isRecentlyDeleted && $0.folderIdentifier == folder.id.description
                            }
                        } else {
                            guard view != "smart" else {
                                throw WorkspaceQueryError(
                                    code: "not_smart_folder",
                                    message: "Folder \(folderID) is not a smart folder"
                                )
                            }
                            candidates = active().filter { $0.folderIdentifier == folder.id.description }
                        }
                    } else {
                        throw WorkspaceQueryError(
                            code: "folder_not_found",
                            message: "No folder has id \(folderID)"
                        )
                    }
                case "tag":
                    guard let rawTag = try workspaceString("tag", in: arguments, maxLength: 256) else {
                        throw WorkspaceQueryError(code: "invalid_request", message: "tag is required")
                    }
                    let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                        .drop(while: { $0 == "#" }).description
                    guard !tag.isEmpty, !tag.contains("\"") else {
                        throw WorkspaceQueryError(
                            code: "invalid_request",
                            message: "tag must be a tag name without double quotes"
                        )
                    }
                    queryText = "tag:\"\(tag)\""
                    candidates = active()
                case "search":
                    guard let query = try workspaceString("query", in: arguments, maxLength: 4096),
                        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else {
                        throw WorkspaceQueryError(code: "invalid_request", message: "query must not be empty")
                    }
                    queryText = query
                    candidates = active()
                case "day":
                    guard let raw = try workspaceString("day", in: arguments, maxLength: 10) else {
                        throw WorkspaceQueryError(code: "invalid_request", message: "day is required")
                    }
                    let field =
                        try workspaceString(
                            "field",
                            in: arguments,
                            maxLength: 16,
                            choices: ["created", "modified"]
                        ) ?? "modified"
                    guard let day = workspaceDay(fromISO: raw) else {
                        throw WorkspaceQueryError(
                            code: "invalid_request",
                            message: raw.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
                                ? "day must be a real YYYY-MM-DD date"
                                : "day must be YYYY-MM-DD"
                        )
                    }
                    let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day
                    candidates = active().filter { candidate in
                        guard let date = field == "created" ? candidate.created : candidate.modified else {
                            return false
                        }
                        return date >= day && date < next
                    }
                case "deleted":
                    deleted = true
                    candidates = candidates.filter(\.isRecentlyDeleted)
                case "pinned":
                    candidates = active().filter(\.isPinned)
                case "today", "week":
                    let startDay =
                        view == "today"
                        ? calendar.startOfDay(for: today)
                        : calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: today)) ?? today
                    candidates = active().filter { ($0.modified ?? .distantPast) >= startDay }
                case "checklists", "attachments":
                    candidates = active()
                    for index in candidates.indices {
                        if let id = TopoText.Note.ID(candidates[index].identifier) {
                            fillWorkspaceTraits(&candidates[index], noteID: id, in: snapshot)
                        }
                    }
                    if view == "checklists" {
                        candidates = candidates.filter { $0.hasChecklist == true }
                    } else {
                        candidates = candidates.filter { $0.hasAttachment == true }
                    }
                case "quick":
                    candidates = active().filter(\.isQuick)
                case "locked":
                    candidates = active().filter(\.isLocked)
                case "shared":
                    candidates = active().filter(\.isShared)
                default:
                    candidates = active()
                }

                let sorted = workspaceSortedCandidates(candidates, sort: sort)
                if let queryText {
                    let parsed: BooleanNoteQuery
                    do {
                        parsed = try parseBooleanNoteQuery(queryText)
                    } catch let error as NotesSearchQueryError {
                        throw WorkspaceQueryError(code: "invalid_query", message: "invalid query: \(error.message)")
                    }
                    var evaluated = sorted
                    let linksByID = workspaceLinksMap(in: snapshot, ids: evaluated.map(\.identifier))
                    for index in evaluated.indices {
                        fillWorkspaceBooleanView(
                            &evaluated[index],
                            load: load,
                            links: linksByID[evaluated[index].identifier] ?? [],
                            in: snapshot
                        )
                    }
                    let result = try workspaceQueryPage(
                        sorted: evaluated,
                        query: parsed,
                        sort: sort,
                        cursor: cursor,
                        limit: limit,
                        scanLimit: 10_000
                    )
                    var page = result.items
                    for index in page.indices {
                        workspaceEnrichPageItem(&page[index], in: snapshot)
                    }
                    var object: [String: Value] = [
                        "items": .array(page.map { workspaceListItem($0, deleted: deleted) }),
                        "nextCursor": result.nextCursor.map { .string($0) } ?? .null,
                        "coverage": .object(result.coverage),
                    ]
                    if view == "smart" || view == "folder" {
                        object["query"] = .string(queryText)
                    }
                    return .object(object)
                }
                let result = try workspaceListPage(sorted: sorted, sort: sort, cursor: cursor, limit: limit)
                var page = result.items
                for index in page.indices {
                    workspaceEnrichPageItem(&page[index], in: snapshot)
                }
                return .object([
                    "items": .array(page.map { workspaceListItem($0, deleted: deleted) }),
                    "nextCursor": result.nextCursor.map { .string($0) } ?? .null,
                ])
            }
        }
    }

    /// A real calendar day from `YYYY-MM-DD` text, at local midnight.
    private func workspaceDay(fromISO text: String) -> Date? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4,
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
            parts[1].count == 2, parts[2].count == 2,
            parts.allSatisfy({ $0.allSatisfy(\.isNumber) })
        else { return nil }
        guard let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: day)) else {
            return nil
        }
        let made = Calendar.current.dateComponents([.year, .month, .day], from: date)
        guard made.year == year, made.month == month, made.day == day else { return nil }
        return Calendar.current.startOfDay(for: date)
    }

    /// Whether an attachment identifier has a file in the snapshot.
    private func workspaceAttachmentHasFile(
        _ identifier: String,
        in snapshot: TopoText.Store.Snapshot
    ) -> Bool {
        guard let attachment = TopoText.Note.Attachment.ID(identifier) else { return false }
        do {
            return try snapshot.fileURL(for: attachment) != nil
        } catch {
            return false
        }
    }

    /// Reads a returned page note's contents for its checklist progress,
    /// attachment count, preview, and lead visual, when not already read.
    private func workspaceEnrichPageItem(
        _ candidate: inout WorkspaceCandidate,
        in snapshot: TopoText.Store.Snapshot
    ) {
        guard candidate.checklistTotal == nil, let id = TopoText.Note.ID(candidate.identifier) else { return }
        guard let content = try? snapshot.content(for: id) else {
            candidate.bodyKnown = false
            return
        }
        candidate.bodyKnown = true
        candidate.bodyPreview = content.plainText()
        let traits = NoteTraits(content: content)
        candidate.hasChecklist = traits.features.contains(.checklist)
        candidate.hasAttachment = traits.features.contains(.attachment)
        let counts = checklistCounts(in: content)
        candidate.checklistDone = counts.done
        candidate.checklistTotal = counts.total
        let attachments = attachmentValues(in: content) { _ in nil }.values
        candidate.attachmentCount = attachments.count
        let kinds = attachments.map { $0.objectValue?["kind"]?.stringValue ?? "" }
        if let index = firstImageIndex(kinds: kinds),
            let attachmentID = attachments[index].objectValue?["@id"]?.stringValue,
            workspaceAttachmentHasFile(attachmentID, in: snapshot)
        {
            candidate.thumb = attachmentID
        }
    }

    // MARK: - Detail

    private func workspaceDetail(_ arguments: [String: Value]) async throws -> Value {
        guard let value = arguments["identifier"], !value.isNull else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "identifier must be a note UUID or numeric id"
            )
        }
        let reference: String
        if let number = value.intValue {
            guard number > 0 else {
                throw WorkspaceQueryError(
                    code: "invalid_request",
                    message: "identifier must be a note UUID or numeric id"
                )
            }
            reference = String(number)
        } else if let text = value.stringValue {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 128, !trimmed.contains("\0") else {
                throw WorkspaceQueryError(
                    code: "invalid_request",
                    message: "identifier must be a note UUID or numeric id"
                )
            }
            reference = trimmed
        } else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "identifier must be a note UUID or numeric id"
            )
        }
        try checkDatabaseAccess()
        let id: TopoText.Note.ID
        var precomputedKeys: [String: Int] = [:]
        if reference.allSatisfy(\.isNumber), let pk = Int(reference) {
            let (_, keys) = try await workspaceLoadForQuery()
            guard let uuid = keys.first(where: { $0.value == pk })?.key,
                let found = TopoText.Note.ID(uuid)
            else {
                throw WorkspaceQueryError(code: "note_not_found", message: "No note matches \(reference)")
            }
            id = found
            precomputedKeys = keys
        } else if let script = NotesScriptID(reference), script.kind == .note {
            guard let uuid = try? await idMapper.uuids(forScriptIDs: [reference])[reference],
                let found = TopoText.Note.ID(uuid)
            else {
                throw WorkspaceQueryError(code: "note_not_found", message: "No note matches \(reference)")
            }
            id = found
        } else {
            guard let found = TopoText.Note.ID(await storedIdentifier(reference, kind: .note)) else {
                throw WorkspaceQueryError(
                    code: "invalid_request",
                    message: "identifier must be a note UUID or numeric id"
                )
            }
            id = found
        }
        if precomputedKeys.isEmpty {
            // Row keys for the note and its folders, read before the detail
            // snapshot (the mapper is asynchronous; a snapshot is not).
            let folderIDs = try await withStore { store in
                try await store.withSnapshot { snapshot in
                    try snapshot.folders().map(\.id.description)
                }
            }
            precomputedKeys = await workspacePrimaryKeys(forUUIDs: [id.description] + folderIDs)
        }
        let keys = precomputedKeys
        let sharedIDs = await workspaceSharedIDs()
        let quickIDs = await workspaceQuickIDs()
        return try await withStore { store in
            try await store.withSnapshot { snapshot -> Value in
                let note: TopoText.Note
                do {
                    note = try snapshot.note(for: id)
                } catch {
                    throw WorkspaceQueryError(code: "note_not_found", message: "No note matches \(reference)")
                }
                let folders = try snapshot.folders()
                let folder = note.folderID.flatMap { folderID in folders.first { $0.id == folderID } }
                let content: TopoText.Note.Content
                do {
                    content = try snapshot.content(for: id)
                } catch {
                    if note.isLocked {
                        throw WorkspaceQueryError(
                            code: "note_locked",
                            message: "The note \(reference) is locked with a password, so its contents can't be read."
                        )
                    }
                    throw WorkspaceQueryError(
                        code: "invalid_request",
                        message: "The note \(reference) could not be read."
                    )
                }
                var candidate = WorkspaceCandidate(
                    identifier: note.id.description,
                    pk: keys[note.id.description.uppercased()],
                    title: note.title,
                    snippet: note.snippet,
                    folderIdentifier: note.folderID?.description,
                    folderID: note.folderID.flatMap { keys[$0.description.uppercased()] },
                    folderName: folder?.name,
                    accountName: folder?.account?.name,
                    created: note.creationDate,
                    modified: note.modificationDate,
                    isPinned: note.isPinned,
                    isLocked: note.isLocked,
                    isRecentlyDeleted: note.isRecentlyDeleted,
                    isShared: sharedIDs?.contains(note.id.description.uppercased()) ?? false,
                    isQuick: quickIDs?.contains(note.id.description.uppercased()) ?? false
                )
                let tags = (try? readIfSupported { try snapshot.tags(for: [id]) }) ?? nil
                candidate.tags = (tags?[id] ?? []).map { String($0.text.drop(while: { $0 == "#" })) }
                fillWorkspaceTraits(&candidate, noteID: id, in: snapshot)
                var object = workspaceListItem(candidate, deleted: note.isRecentlyDeleted).objectValue ?? [:]
                let blocks = noteBlocks(
                    in: content,
                    identifier: id.description,
                    folderIdentifier: note.folderID?.description
                )
                object["blocks"] = .array(blocks)
                object["markdown"] = .string(content.markdown())
                object["body"] = .string(content.plainText())
                object["outline"] = .array(workspaceOutline(blocks: blocks))
                object["checklistItems"] = .array(workspaceChecklistItems(blocks: blocks))
                object["wordCount"] = .int(NoteTraits(content: content).wordCount)
                object["charCount"] = .int(content.plainText().count)
                var tables: [String: Value] = [:]
                for table in noteTableValues(in: content) {
                    guard let fields = table.objectValue, let key = fields["@id"]?.stringValue else { continue }
                    var entry = fields
                    entry.removeValue(forKey: "@id")
                    tables[key] = .object(entry)
                }
                object["tables"] = .object(tables)
                var cards: [String: Value] = [:]
                for card in noteLinkCards(in: content) {
                    var entry: [String: Value] = [
                        "url": .string(card.url),
                        "title": .string(card.title ?? card.url),
                        "hasPreview": .bool(workspaceAttachmentHasFile(card.id, in: snapshot)),
                    ]
                    if let summary = card.summary { entry["summary"] = .string(summary) }
                    cards[card.id] = .object(entry)
                }
                object["linkCards"] = .object(cards)
                object["attachments"] = .array(
                    attachmentValues(in: content) { attachment in
                        guard let url = try? snapshot.fileURL(for: attachment.id) else { return nil }
                        return try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    }.values
                )
                var backlinks: [Value] = []
                let links = (try? readIfSupported { try snapshot.backlinks(to: id) }) ?? nil
                var sources: [(note: TopoText.Note, link: TopoText.Note.Link)] = []
                for link in links ?? [] where link.sourceID != id {
                    if let source = try? snapshot.note(for: link.sourceID) {
                        sources.append((source, link))
                    }
                }
                sources.sort {
                    ($0.note.modificationDate ?? .distantPast) > ($1.note.modificationDate ?? .distantPast)
                }
                for source in sources.prefix(100) {
                    let sourceFolder = source.note.folderID.flatMap { folderID in
                        folders.first { $0.id == folderID }
                    }
                    var entry: [String: Value] = [
                        "identifier": .string(source.note.id.description),
                        "title": .string(source.note.title.isEmpty ? "Untitled" : source.note.title),
                        "folder": .string(sourceFolder?.name ?? ""),
                        "modified": source.note.modificationDate.map { .string($0.formatted(.iso8601)) } ?? .null,
                    ]
                    if let pk = keys[source.note.id.description.uppercased()] {
                        entry["id"] = .int(pk)
                    }
                    backlinks.append(.object(entry))
                }
                object["backlinks"] = .array(backlinks)
                object["revisionHint"] =
                    appleCheckpointToken(for: note.modificationDate).map {
                        .string($0)
                    } ?? .null
                return .object(object)
            }
        }
    }

    // MARK: - Images

    private func workspaceImages(_ arguments: [String: Value]) async throws -> Value {
        guard let raw = arguments["identifiers"]?.arrayValue else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "identifiers must list 1 to \(workspaceMaxImageIdentifiers) identifiers"
            )
        }
        guard (1 ... workspaceMaxImageIdentifiers).contains(raw.count) else {
            throw WorkspaceQueryError(
                code: "invalid_request",
                message: "identifiers must list 1 to \(workspaceMaxImageIdentifiers) identifiers"
            )
        }
        var rawStrings: [String] = []
        for entry in raw {
            guard let text = entry.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                text.count <= 128
            else {
                throw WorkspaceQueryError(
                    code: "invalid_request",
                    message: "identifiers must contain identifier strings"
                )
            }
            rawStrings.append(text)
        }
        let identifiers = workspaceIdentifierList(rawStrings, maximum: workspaceMaxImageIdentifiers)
        let size =
            try workspaceString(
                "size",
                in: arguments,
                maxLength: 8,
                choices: ["small", "large"]
            ) ?? "small"
        // Attachment scripting ids name no UUID through the mapper (which
        // translates notes and folders), so they are omitted below.
        return try await withStore { store in
            try await store.withSnapshot { snapshot -> Value in
                // One at a time, charged to the response budget as it is
                // encoded: loading every image first (24 × up to 25 MiB)
                // and encoding twice only to measure blew memory long
                // before the budget could refuse anything.
                var items: [String: Value] = [:]
                var omittedReasons: [String: String] = [:]
                var budgetUsed = 0
                for identifier in identifiers {
                    if let script = NotesScriptID(identifier), script.kind == .attachment {
                        omittedReasons[identifier] = "invalid_identifier"
                        continue
                    }
                    let attempts = [identifier, identifier.uppercased()]
                    var url: URL?
                    var locked = false
                    for attempt in attempts {
                        guard let attachmentID = TopoText.Note.Attachment.ID(attempt) else { continue }
                        do {
                            url = try snapshot.fileURL(for: attachmentID)
                            if url != nil { break }
                        } catch let error as TopoText.NotesError {
                            switch error {
                            case .noteLocked:
                                locked = true
                                break
                            default:
                                continue
                            }
                        } catch {
                            continue
                        }
                        if locked { break }
                    }
                    if locked {
                        omittedReasons[identifier] = "locked"
                        continue
                    }
                    guard let url else {
                        omittedReasons[identifier] = "not_found"
                        continue
                    }
                    let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let fileSize, fileSize <= 25 * 1024 * 1024 else {
                        omittedReasons[identifier] = fileSize == nil ? "unreadable" : "too_large"
                        continue
                    }
                    guard let data = try? Data(contentsOf: url) else {
                        omittedReasons[identifier] = "unreadable"
                        continue
                    }
                    let mime = sniffImageMimeType(data)
                    let payload: (data: Data, mimeType: String, width: Int?, height: Int?)
                    switch workspaceImageDecision(fileBytes: fileSize, mimeType: mime, size: size) {
                    case .omit(let reason):
                        omittedReasons[identifier] = reason
                        continue
                    case .passthrough:
                        let dimensions = workspaceImageDimensions(data)
                        payload = (data, mime ?? "image/jpeg", dimensions?.0, dimensions?.1)
                    case .downscale(let maxDimension):
                        guard
                            let scaled = ImageDownscale.scaled(
                                data,
                                maxDimension: maxDimension,
                                mimeType: mime
                            )
                        else {
                            omittedReasons[identifier] = "unreadable_image"
                            continue
                        }
                        payload = (scaled.data, scaled.mimeType, scaled.width, scaled.height)
                    }
                    // Charge the budget by the encoded length (4 chars per 3
                    // bytes) before encoding; encode exactly once, only for
                    // an image that fits (the same first-fit order
                    // workspaceImageBudget applies).
                    let encodedLength = 4 * ((payload.data.count + 2) / 3)
                    guard budgetUsed + encodedLength <= workspaceImageResponseBudget else {
                        omittedReasons[identifier] = "budget_exceeded"
                        continue
                    }
                    budgetUsed += encodedLength
                    var item: [String: Value] = [
                        "mimeType": .string(payload.mimeType),
                        "data": .string(payload.data.base64EncodedString()),
                    ]
                    if let width = payload.width, let height = payload.height {
                        item["width"] = .int(width)
                        item["height"] = .int(height)
                    }
                    items[identifier] = .object(item)
                }
                let omitted = identifiers.compactMap { identifier -> Value? in
                    omittedReasons[identifier].map { reason in
                        .object(["identifier": .string(identifier), "reason": .string(reason)])
                    }
                }
                return .object([
                    "items": .object(items),
                    "omitted": .array(omitted),
                ])
            }
        }
    }

    /// The pixel size in an image's header, for a passthrough return.
    private func workspaceImageDimensions(_ data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return (image.width, image.height)
    }

    // MARK: - Mentions

    private func workspaceMentions(_ arguments: [String: Value]) async throws -> Value {
        let query = try workspaceString("query", in: arguments, maxLength: 512) ?? ""
        let load = try await withStore { store in
            try await store.withSnapshot { snapshot in
                try workspaceLoad(in: snapshot)
            }
        }
        let folderNames = Dictionary(
            load.folders.map { ($0.id.description, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let notes = load.notes
            .filter { !$0.isRecentlyDeleted }
            .map { note in
                WorkspaceMentionNote(
                    identifier: note.id.description,
                    title: note.title,
                    snippet: note.snippet,
                    folderName: note.folderID.flatMap { folderNames[$0.description] }
                )
            }
        let folders =
            load.folders.map {
                WorkspaceMentionFolder(identifier: $0.id.description, name: $0.name, kind: "folder")
            }
            + load.smartFolders.map {
                WorkspaceMentionFolder(identifier: $0.id.description, name: $0.name, kind: "smartFolder")
            }
        return .object(["items": .array(workspaceMentionItems(notes: notes, folders: folders, query: query))])
    }
}
