import AppKit
import Foundation
import LinkPresentation

/// The pure half of the private Notes tools: the settings that gate them, argument validation,
/// request building, and response parsing. It makes no NotesShared calls.
/// Those live in `NotesSharedBridge.m`, which this file reaches by class name, so everything
/// here is unit tested without Apple's private framework.
///
/// Behavior follows the documented behavior of sweetrb/apple-notes-mcp's native features
/// (native tags, checklists, tables, pinning, note links, rich append, Markdown creation).
/// No code from that project is used.
enum NotesPrivate {
    /// The setting that turns the private tools on. On unless the person turned it off (Oliver, 2026-12-02);
    /// a stored value, on or off, always wins.
    ///
    /// It covers their reads too, because every one of them goes through the unsupported
    /// NotesShared framework. Changes also need "Allow tools that make changes"; reads don't.
    static let settingKey = "notesPrivateEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: settingKey) as? Bool ?? true
    }

    static let disabledMessage =
        "Private Notes features are off. Turn on \"Private Notes features\" in iMCP+ Settings under Notes. They use Apple's unsupported NotesShared framework, which can change in any macOS update."

    static let writesDisabledMessage =
        "Changing notes is turned off. Turn on \"Allow tools that make changes\" in iMCP+'s Notes settings to use this."

    /// An input or bridge error with a stable code.
    struct Failure: LocalizedError, CustomStringConvertible, Equatable {
        let code: String
        let message: String
        var description: String { message }
        var errorDescription: String? { message }
    }

    /// One call into the bridge.
    struct Request {
        let action: String
        let args: [String: Any]
        /// The content hash that the caller read for each note that this write changes, keyed by the
        /// note's id as `args` names it. `run` checks them before the write reaches the bridge.
        var expectedHashes: [String: String] = [:]

        var json: String {
            let object: [String: Any] = ["action": action, "args": args]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Argument helpers

    private static func fail(_ code: String, _ message: String) -> Failure {
        Failure(code: code, message: message)
    }

    static func reject(_ args: [String: Any], allowed: Set<String>) throws {
        if let unknown = args.keys.filter({ !allowed.contains($0) }).sorted().first {
            throw fail("unknown_property", "Unknown property \"\(unknown)\".")
        }
    }

    static func string(
        _ args: [String: Any],
        _ key: String,
        required: Bool = false,
        limit: Int = 500,
        trim: Bool = true
    ) throws -> String? {
        guard let raw = args[key], !(raw is NSNull) else {
            if required { throw fail("missing_\(key)", "\(key) is required.") }
            return nil
        }
        guard let value = raw as? String else { throw fail("invalid_\(key)", "\(key) must be a string.") }
        let text = trim ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if required { throw fail("missing_\(key)", "\(key) is required.") }
            throw fail("invalid_\(key)", "\(key) must not be empty.")
        }
        guard text.count <= limit else { throw fail("invalid_\(key)", "\(key) can be at most \(limit) characters.") }
        return text
    }

    static func bool(_ args: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw fail("invalid_\(key)", "\(key) must be true or false.")
        }
        return number.boolValue
    }

    private static func oneOf(_ args: [String: Any], _ key: String, _ allowed: [String]) throws -> String {
        guard let value = try string(args, key, required: true)?.lowercased(), allowed.contains(value) else {
            throw fail("invalid_\(key)", "\(key) must be one of: \(allowed.joined(separator: ", ")).")
        }
        return value
    }

    /// A note id as the other Notes tools return it (`x-coredata://…/ICNote/pN`), the note's UUID,
    /// or a notes:// link that carries the UUID.
    static func noteIdentifier(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("x-coredata://"), text.contains("/ICNote/") { return text }
        if UUID(uuidString: text) != nil { return text }
        if let components = URLComponents(string: text), ["notes", "applenotes"].contains(components.scheme ?? ""),
            let value = components.queryItems?.first(where: { $0.name == "identifier" })?.value,
            UUID(uuidString: value) != nil
        {
            return value
        }
        throw fail(
            "invalid_id",
            "id must be a note id from notes_get, notes_list_recent, or notes_create (x-coredata://…/ICNote/pN), a note UUID, or a notes:// link."
        )
    }

    private static func noteID(_ args: [String: Any], _ key: String = "id") throws -> String {
        try noteIdentifier(try string(args, key, required: true, limit: 600)!)
    }

    // MARK: - Tags

    static let maxTagLength = 64

    /// A tag as Notes stores it: no leading `#`, no whitespace.
    static func cleanTag(_ raw: Any) throws -> String {
        guard let text = raw as? String else { throw fail("invalid_tags", "Each tag must be a string.") }
        var tag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while tag.hasPrefix("#") { tag.removeFirst() }
        guard !tag.isEmpty else { throw fail("invalid_tags", "A tag must not be empty.") }
        guard tag.count <= maxTagLength else {
            throw fail("invalid_tags", "A tag can be at most \(maxTagLength) characters.")
        }
        guard tag.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw fail("invalid_tags", "A tag cannot contain spaces: \"\(tag)\". Notes tags are single words.")
        }
        return tag
    }

    private static func tagList(_ args: [String: Any]) throws -> [String] {
        guard let raw = args["tags"], !(raw is NSNull) else {
            throw fail("missing_tags", "tags is required for this action.")
        }
        guard let list = raw as? [Any], !list.isEmpty else {
            throw fail("invalid_tags", "tags must be a non-empty array of strings.")
        }
        guard list.count <= 100 else { throw fail("invalid_tags", "At most 100 tags per call.") }
        var seen = Set<String>()
        var out: [String] = []
        for item in list {
            let tag = try cleanTag(item)
            if seen.insert(tag.lowercased()).inserted { out.append(tag) }
        }
        return out
    }

    // MARK: - Checklists and tables

    static let maxChecklistItems = 128
    static let maxChecklistItemLength = 1000

    static func checklistItems(_ args: [String: Any]) throws -> [String] {
        guard let raw = args["items"] as? [Any], !raw.isEmpty else {
            throw fail("invalid_items", "items must be a non-empty array of strings.")
        }
        guard raw.count <= maxChecklistItems else {
            throw fail("invalid_items", "At most \(maxChecklistItems) checklist items per call.")
        }
        return try raw.map { item in
            guard let text = (item as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
                throw fail("invalid_items", "Each checklist item must be a non-empty string.")
            }
            guard !text.contains("\n"), !text.contains("\r"), !text.contains("\u{FFFC}") else {
                throw fail("invalid_items", "A checklist item must be one line. Pass one item per entry.")
            }
            guard text.count <= maxChecklistItemLength else {
                throw fail("invalid_items", "A checklist item can be at most \(maxChecklistItemLength) characters.")
            }
            return text
        }
    }

    static let maxTableRows = 1000
    static let maxTableColumns = 100
    static let maxCellLength = 2000

    static func tableRows(_ args: [String: Any]) throws -> [[String]] {
        guard let raw = args["rows"] as? [Any], !raw.isEmpty else {
            throw fail("invalid_rows", "rows must be a non-empty array of rows, each an array of strings.")
        }
        guard raw.count <= maxTableRows else { throw fail("invalid_rows", "At most \(maxTableRows) rows.") }
        var rows: [[String]] = []
        for row in raw {
            guard let cells = row as? [Any], !cells.isEmpty else {
                throw fail("invalid_rows", "Each row must be a non-empty array of strings.")
            }
            guard cells.count <= maxTableColumns else {
                throw fail("invalid_rows", "At most \(maxTableColumns) columns.")
            }
            rows.append(
                try cells.map { cell in
                    guard let text = cell as? String else { throw fail("invalid_rows", "Every cell must be a string.") }
                    guard !text.contains("\t"), !text.contains("\n"), !text.contains("\r"), !text.contains("\u{FFFC}")
                    else {
                        throw fail(
                            "invalid_rows",
                            "A cell cannot contain a tab or a line break. Notes tables take one line per cell."
                        )
                    }
                    guard text.count <= maxCellLength else {
                        throw fail("invalid_rows", "A cell can be at most \(maxCellLength) characters.")
                    }
                    return text
                }
            )
        }
        let width = rows[0].count
        guard rows.allSatisfy({ $0.count == width }) else {
            throw fail("invalid_rows", "Every row must have the same number of cells.")
        }
        return rows
    }

    static let maxContentLength = 200_000

    // MARK: - Expected content

    /// The content hash given for the one note `id`, as that note's entry, or no entry without one.
    private static func expectedHash(_ args: [String: Any], for id: String) throws -> [String: String] {
        guard let hash = try string(args, "expectedContentHash", limit: 128) else { return [:] }
        return [id: hash]
    }

    /// The content hashes of a call that changes several notes: `expectedContentHashes`, keyed by
    /// note id, or `expectedContentHash` when there is one note. Given at all, they cover every note.
    private static func expectedHashes(_ args: [String: Any], for ids: [String]) throws -> [String: String] {
        let notes = Set(ids.map { $0.uppercased() })
        guard let raw = args["expectedContentHashes"], !(raw is NSNull) else {
            let one = try expectedHash(args, for: ids[0])
            guard one.isEmpty || notes.count == 1 else {
                throw fail(
                    "invalid_arguments",
                    "expectedContentHash is for one note. Pass expectedContentHashes, keyed by note id, for several."
                )
            }
            return one
        }
        guard args["expectedContentHash"] == nil else {
            throw fail("invalid_arguments", "Pass expectedContentHash or expectedContentHashes, not both.")
        }
        let wrong = fail(
            "invalid_expectedContentHashes",
            "expectedContentHashes must be an object of content hashes keyed by note id."
        )
        guard let object = raw as? [String: Any] else { throw wrong }
        var given: [String: String] = [:]
        for (key, value) in object {
            guard let hash = value as? String, !hash.isEmpty else { throw wrong }
            given[try noteIdentifier(key).uppercased()] = hash
        }
        guard Set(given.keys) == notes else {
            throw fail(
                "invalid_expectedContentHashes",
                "expectedContentHashes needs one entry for each note in ids (and id), keyed as given there, and no others."
            )
        }
        return Dictionary(ids.map { ($0, given[$0.uppercased()]!) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Request builders, one per tool

    /// Turns one tool call into a bridge request, or throws a clear input error.
    static func request(tool: String, arguments args: [String: Any]) throws -> Request {
        switch tool {
        case "notes_status":
            try reject(args, allowed: [])
            return Request(action: "status", args: [:])
        case "notes_structure":
            try reject(args, allowed: ["id", "blocks", "paragraphs"])
            return Request(
                action: "structure",
                args: [
                    "id": try noteID(args), "blocks": try bool(args, "blocks") ?? false,
                    "paragraphs": try bool(args, "paragraphs") ?? false,
                ]
            )
        case "notes_native_tags": return try tags(args)
        case "notes_pin":
            try reject(
                args,
                allowed: [
                    "id", "pinned", "expected_pinned", "expectedContentHash", "folderIdentifier",
                    "folder_identifier", "dryRun", "dry_run", "revisionBefore", "revision_before",
                ]
            )
            guard let pinned = try bool(args, "pinned") else { throw fail("missing_pinned", "pinned is required.") }
            let id = try noteID(args)
            var out: [String: Any] = ["id": id, "pinned": pinned]
            let explicitPinned = try bool(args, "expected_pinned")
            if let explicitPinned { out["expectedPinned"] = explicitPinned }
            if let folder = try folderGuard(args) { out["folderIdentifier"] = folder }
            let guardResult = try revisionGuard(args, for: id, what: "pin")
            if let token = guardResult.token, let bound = tokenPinned(token) {
                if let explicitPinned, explicitPinned != bound {
                    throw fail(
                        "invalid_arguments",
                        "Pass revisionBefore or expected_pinned, not both unless they agree."
                    )
                }
                out["expectedPinned"] = bound
            }
            if guardResult.dryRun { out["dryRun"] = true }
            return Request(action: "pin", args: out, expectedHashes: guardResult.expected)
        case "notes_checklist": return try checklist(args)
        case "notes_table": return try table(args)
        case "notes_link": return try link(args)
        case "notes_stored_transcript": return try storedTranscript(args)
        case "notes_list_drawings": return try listDrawings(args)
        case "notes_create_smart_folder": return try createSmartFolder(args)
        case "notes_delete_smart_folder": return try deleteSmartFolder(args)
        case "notes_append_rich": return try appendRich(args)
        case "notes_create_markdown":
            try reject(args, allowed: ["markdown", "blocks", "title", "folder", "account", "linkify"])
            var markdown: String
            if args["blocks"] != nil {
                guard args["markdown"] == nil else {
                    throw fail("invalid_arguments", "Pass markdown or blocks, not both.")
                }
                guard let blocks = args["blocks"] as? [Any] else {
                    throw fail("invalid_blocks", "blocks must be an array of blocks.")
                }
                do {
                    markdown = try markdownFromNoteBlocks(blocks)
                } catch let error as NoteBlocksError {
                    throw fail("invalid_blocks", error.message)
                }
                guard markdown.count <= maxContentLength else {
                    throw fail(
                        "invalid_markdown",
                        "markdown can be at most \(maxContentLength) characters."
                    )
                }
            } else {
                markdown = try string(args, "markdown", required: true, limit: maxContentLength, trim: false)!
            }
            if let title = try string(args, "title", limit: 250) {
                guard !title.contains("\n") else { throw fail("invalid_title", "title must be one line.") }
                markdown = createMarkdownBody(title: title, markdown: markdown)
            }
            var out: [String: Any] = ["markdown": markdown]
            if let folder = try string(args, "folder", limit: 2000) { out["folder"] = folder }
            if let account = try string(args, "account", limit: 200) { out["account"] = account }
            if let linkify = try bool(args, "linkify") { out["linkify"] = linkify }
            return Request(action: "create_markdown", args: out)
        default:
            throw fail("unknown_tool", "Unknown private Notes tool \(tool).")
        }
    }

    /// The rich append: `content`, or `blocks` rendered as Markdown (format forced to markdown), at
    /// the end (`position` end, the default) or below the title (`position` start). The engine's
    /// guarded two-step add-content maps onto it: `dryRun` previews and returns a revisionBefore
    /// token, and `revisionBefore` (or the engine's spelling) derives the expected content hash
    /// the write is held to. `folderIdentifier` is checked by the bridge in the call that writes.
    private static func appendRich(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "id", "note_id", "note_uuid", "content", "blocks", "format", "position", "linkify",
                "expectedContentHash", "folderIdentifier", "folder_identifier",
                "dryRun", "dry_run", "revisionBefore", "revision_before",
                "preserveAttachments", "preserve_attachments", "unguarded",
            ]
        )
        let id = try appendNoteID(args)
        let position = try appendPosition(args)
        let dryRun = try appendFlag(args, "dryRun", "dry_run")
        let preserve = try appendFlag(args, "preserveAttachments", "preserve_attachments")
        let folder = try folderGuard(args)
        let hasContent = args["content"] != nil && !(args["content"] is NSNull)
        let hasBlocks = args["blocks"] != nil && !(args["blocks"] is NSNull)
        guard !(hasContent && hasBlocks) else {
            throw fail("invalid_arguments", "Pass content or blocks, not both.")
        }
        let format: String
        let content: String
        if hasBlocks {
            if let given = try string(args, "format", limit: 20)?.lowercased(), given != "markdown" {
                throw fail(
                    "invalid_format",
                    "blocks are added as Markdown, so format must be markdown or left out."
                )
            }
            format = "markdown"
            guard let blocks = args["blocks"] as? [Any] else {
                throw fail("invalid_blocks", "blocks must be an array of blocks.")
            }
            if let first = blocks.first as? [String: Any], first["type"] as? String == "title" {
                throw fail(
                    "invalid_blocks",
                    "\(position == "start" ? "prepend" : "append") does not accept a title block"
                )
            }
            do {
                content = try markdownFromNoteBlocks(blocks)
            } catch let error as NoteBlocksError {
                throw fail("invalid_blocks", error.message)
            }
            guard !content.isEmpty else {
                throw fail("invalid_blocks", "blocks must contain at least one block.")
            }
            guard content.count <= maxContentLength else {
                throw fail(
                    "invalid_content",
                    "content can be at most \(maxContentLength) characters."
                )
            }
            if preserve { try validatePreservedAppendBlocks(blocks) }
        } else {
            format = try args["format"] == nil ? "plaintext" : oneOf(args, "format", ["plaintext", "markdown"])
            content = try string(args, "content", required: true, limit: maxContentLength, trim: false)!
        }
        let expectedText = try string(args, "expectedContentHash", limit: 128)
        let revisionText = try appendRevisionText(args)
        // The engine's --unguarded: write without the revision check. It can't be combined
        // with dryRun, revisionBefore, or expectedContentHash, as the engine refuses those mixes.
        let unguarded = try bool(args, "unguarded") ?? false
        let expected: [String: String]
        if unguarded {
            guard !dryRun, revisionText == nil, expectedText == nil else {
                throw fail(
                    "invalid_arguments",
                    "unguarded can't be combined with dryRun, revisionBefore, or expectedContentHash."
                )
            }
            expected = [:]
        } else if dryRun {
            guard revisionText == nil else {
                throw fail("invalid_arguments", "dryRun takes no revisionBefore.")
            }
            guard expectedText == nil else {
                throw fail("invalid_arguments", "dryRun takes no expectedContentHash.")
            }
            expected = [:]
        } else if let revisionText {
            let revision: MoveRevision
            do {
                revision = try decodeMoveRevision(revisionText, what: "append")
            } catch let error as MoveRevisionError {
                throw fail("invalid_revisionBefore", error.message)
            }
            if let expectedText, expectedText != revision.hash {
                throw fail(
                    "invalid_arguments",
                    "Pass revisionBefore or expectedContentHash, not both unless they agree."
                )
            }
            expected = [id: revision.hash]
        } else if let expectedText {
            expected = [id: expectedText]
        } else {
            throw fail(
                "missing_expectedContentHash",
                "expectedContentHash is required: read the note with notes_get and pass its contentHash. "
                    + "Or run with dryRun first and pass its revisionBefore."
            )
        }
        var out: [String: Any] = ["id": id, "content": content, "format": format, "position": position]
        if let linkify = try bool(args, "linkify") { out["linkify"] = linkify }
        if let folder { out["folderIdentifier"] = folder }
        if preserve { out["preserveAttachments"] = true }
        if dryRun { out["dryRun"] = true }
        return Request(action: "append", args: out, expectedHashes: expected)
    }

    /// The note `id`, under any of the spellings the engine's tools took (`note_id`, `note_uuid`).
    private static func appendNoteID(_ args: [String: Any]) throws -> String {
        var values: [String] = []
        for key in ["id", "note_id", "note_uuid"] {
            if let value = try string(args, key, limit: 600) {
                values.append(try noteIdentifier(value))
            }
        }
        guard let first = values.first else { throw fail("missing_id", "id is required.") }
        guard values.allSatisfy({ $0.caseInsensitiveCompare(first) == .orderedSame }) else {
            throw fail("invalid_arguments", "Pass id, note_id, or note_uuid, not conflicting values.")
        }
        return first
    }

    /// Where the added text goes: "end" (the engine's append) or "start" (its prepend, below the
    /// title), under either spelling. The default is the end.
    private static func appendPosition(_ args: [String: Any]) throws -> String {
        guard let raw = try string(args, "position", limit: 20) else { return "end" }
        switch raw.lowercased() {
        case "end", "append": return "end"
        case "start", "prepend": return "start"
        default:
            throw fail(
                "invalid_position",
                "position must be start or end (the engine's prepend and append also work)."
            )
        }
    }

    /// A boolean under its camelCase and engine spellings; both given and disagreeing refuses.
    private static func appendFlag(_ args: [String: Any], _ camel: String, _ snake: String) throws -> Bool {
        let camelValue = try bool(args, camel)
        let snakeValue = try bool(args, snake)
        if let camelValue, let snakeValue, camelValue != snakeValue {
            throw fail("invalid_arguments", "Pass \(camel) or \(snake), not both.")
        }
        return camelValue ?? snakeValue ?? false
    }

    /// The revisionBefore token, under either spelling.
    private static func appendRevisionText(_ args: [String: Any]) throws -> String? {
        let camel = try string(args, "revisionBefore", limit: 1024)
        let snake = try string(args, "revision_before", limit: 1024)
        if let camel, let snake, camel != snake {
            throw fail("invalid_arguments", "Pass revisionBefore or revision_before, not both.")
        }
        return camel ?? snake
    }

    /// The guarded two-step for a one-note change, as the rich append takes it: `dryRun` previews
    /// and mints a revisionBefore, and a real change with `revisionBefore` is held to the hash the
    /// token bound (an `expectedContentHash` beside it must agree). Without either, an
    /// `expectedContentHash` is taken as given, when the caller gave one. `what` names the dry run
    /// for a bad token's refusal.
    private static func revisionGuard(
        _ args: [String: Any],
        for id: String,
        what: String
    ) throws -> (expected: [String: String], dryRun: Bool, token: String?) {
        let dryRun = try appendFlag(args, "dryRun", "dry_run")
        let token = try appendRevisionText(args)
        let expectedText = try string(args, "expectedContentHash", limit: 128)
        if dryRun {
            guard token == nil else { throw fail("invalid_arguments", "dryRun takes no revisionBefore.") }
            guard expectedText == nil else {
                throw fail("invalid_arguments", "dryRun takes no expectedContentHash.")
            }
            return ([:], true, nil)
        }
        if let token {
            let revision: MoveRevision
            do {
                revision = try decodeMoveRevision(token, what: what)
            } catch let error as MoveRevisionError {
                throw fail("invalid_revisionBefore", error.message)
            }
            if let expectedText, expectedText != revision.hash {
                throw fail(
                    "invalid_arguments",
                    "Pass revisionBefore or expectedContentHash, not both unless they agree."
                )
            }
            return ([id: revision.hash], false, token)
        }
        return (expectedText.map { [id: $0] } ?? [:], false, nil)
    }

    /// Refuses a dry run or token where the action has neither (a read, or the multi-note tag
    /// replace, whose tokens would be one per note).
    private static func refuseRevisionGuard(_ args: [String: Any], _ message: String) throws {
        if try appendFlag(args, "dryRun", "dry_run") {
            throw fail("invalid_arguments", message)
        }
        guard try appendRevisionText(args) == nil else { throw fail("invalid_arguments", message) }
    }

    /// The pinned state a pin dry run bound into its token, when it minted one. The token is a
    /// move revision (`v`, `note`, `folder`, `hash`) with this one extra field, read back here so
    /// the real pin can derive its `expectedPinned` from the preview.
    private static func tokenPinned(_ token: String) -> Bool? {
        guard let data = Data(base64Encoded: token),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let pinned = object["pinned"] as? String
        else { return nil }
        return pinned == "true" ? true : pinned == "false" ? false : nil
    }

    /// A pin revision token: the move revision fields, plus the pinned state the dry run read.
    private static func encodePinRevision(_ revision: MoveRevision, pinned: Bool?) -> String {
        guard let pinned else { return encodeMoveRevision(revision) }
        let object: [String: String] = [
            "v": "1", "note": revision.note, "folder": revision.folder, "hash": revision.hash,
            "pinned": pinned ? "true" : "false",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return data.base64EncodedString()
    }

    /// The change-arguments digest a dry-run token bound, when it minted one. The token is a
    /// move revision with this one extra field (`args`), as a pin token's pinned state rides
    /// along; `decodeMoveRevision` ignores it, so old tokens read as unbound here.
    private static func tokenArgsDigest(_ token: String) -> String? {
        guard let data = Data(base64Encoded: token),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let digest = object["args"] as? String, !digest.isEmpty
        else { return nil }
        return digest
    }

    /// A digest of a builder's normalized change arguments (its canonical bridge args), for
    /// binding those arguments into a dry run's token: the apply then refuses a token whose
    /// arguments differ from the preview's, as the engine's review token refuses a changed
    /// change. `dryRun` is the preview switch itself and `expectedRevisions` is added only
    /// when the write is held, so neither binds. Nil when the arguments cannot be serialized
    /// (the builders only put JSON values there, so this does not happen).
    static func changeArgsDigest(_ args: [String: Any]) -> String? {
        var normalized = args
        normalized.removeValue(forKey: "dryRun")
        normalized.removeValue(forKey: "expectedRevisions")
        guard let data = try? JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys])
        else { return nil }
        return sha256Hex(data)
    }

    /// A paragraph's text as the bridge's after-match and heading searches read it
    /// (`normalizedParagraphTextForMatch` in NotesSharedBridge.m): attachment glyphs gone,
    /// ends trimmed of whitespace and newlines. Mirrored here so a preview's resolution
    /// agrees with the writing call's.
    static func normalizedParagraphTextForMatch(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text-only incoming blocks an attachment-preserving append takes, as the engine's compose
    /// validates them: no divider, table, attachment, rich link card, or note-link run, because any
    /// of those would add an attachment the preservation could not account for.
    private static func validatePreservedAppendBlocks(_ blocks: [Any]) throws {
        for (index, raw) in blocks.enumerated() {
            guard let block = raw as? [String: Any] else { continue }
            let type = block["type"] as? String ?? ""
            if ["divider", "attachment", "table"].contains(type) {
                throw fail(
                    "invalid_blocks",
                    "block \(index) (\(type)): attachment-preserving append accepts text and inline hyperlinks only"
                )
            }
            if type == "link" {
                let mode = (block["linkMode"] as? String) ?? (block["mode"] as? String) ?? "rich"
                if mode == "rich" {
                    throw fail(
                        "invalid_blocks",
                        "block \(index) (link): attachment-preserving append rejects rich link cards; use raw or hyperlink mode"
                    )
                }
            }
            var runs: [[String: Any]] = []
            if let blockRuns = block["runs"] as? [Any] {
                runs += blockRuns.compactMap { $0 as? [String: Any] }
            }
            if let items = block["items"] as? [Any] {
                for item in items {
                    if let itemRuns = (item as? [String: Any])?["runs"] as? [Any] {
                        runs += itemRuns.compactMap { $0 as? [String: Any] }
                    }
                }
            }
            if runs.contains(where: { $0["noteLink"] != nil && !($0["noteLink"] is NSNull) }) {
                throw fail(
                    "invalid_blocks",
                    "block \(index): attachment-preserving append does not accept noteLink runs; use link --mode note"
                )
            }
        }
    }

    /// Puts `title` first as a heading, unless the Markdown already opens with a heading.
    static func createMarkdownBody(title: String, markdown: String) -> String {
        let first = markdown.drop(while: { $0.isNewline || $0 == " " })
        if first.hasPrefix("#") { return markdown }
        return "# \(title)\n\n\(markdown)"
    }

    private static func tags(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "action", "id", "ids", "folder", "account", "tags", "old", "new", "expectedContentHash",
                "expectedContentHashes", "folderIdentifier", "folder_identifier",
                "dryRun", "dry_run", "revisionBefore", "revision_before",
            ]
        )
        let action = try oneOf(args, "action", ["list", "add", "remove", "replace"])
        let folderGuardValue = try folderGuard(args)
        switch action {
        case "list":
            if folderGuardValue != nil {
                throw fail("invalid_arguments", "list changes nothing, so it takes no folderIdentifier.")
            }
            try refuseRevisionGuard(args, "list changes nothing, so it takes no dryRun or revisionBefore.")
            if args["expectedContentHash"] != nil || args["expectedContentHashes"] != nil {
                throw fail("invalid_arguments", "list changes nothing, so it takes no content hash.")
            }
            if args["tags"] != nil || args["old"] != nil || args["new"] != nil || args["ids"] != nil {
                throw fail("invalid_arguments", "list takes id, folder, or neither (the account-wide inventory).")
            }
            if args["id"] != nil && args["folder"] != nil {
                throw fail("conflicting_scope", "Pass id or folder, not both.")
            }
            var out: [String: Any] = [:]
            if args["id"] != nil { out["id"] = try noteID(args) }
            if let folder = try string(args, "folder", limit: 2000) { out["folder"] = folder }
            if let account = try string(args, "account", limit: 200) {
                guard out["folder"] != nil else {
                    throw fail("invalid_arguments", "account only applies with folder.")
                }
                out["account"] = account
            }
            return Request(action: "tags.list", args: out)
        case "add", "remove":
            if args["ids"] != nil || args["old"] != nil || args["new"] != nil || args["folder"] != nil
                || args["expectedContentHashes"] != nil
            {
                throw fail("invalid_arguments", "\(action) takes id, tags, and optionally expectedContentHash.")
            }
            let id = try noteID(args)
            var changeArgs: [String: Any] = ["mode": action, "id": id, "tags": try tagList(args)]
            if let folderGuardValue { changeArgs["folderIdentifier"] = folderGuardValue }
            let guardResult = try revisionGuard(args, for: id, what: "tag change")
            if guardResult.dryRun { changeArgs["dryRun"] = true }
            return Request(
                action: "tags.change",
                args: changeArgs,
                expectedHashes: guardResult.expected
            )
        default:
            try refuseRevisionGuard(
                args,
                "replace changes several notes, so it takes no dryRun or revisionBefore; add and remove one note at a time do."
            )
            if args["tags"] != nil || args["folder"] != nil {
                throw fail("invalid_arguments", "replace takes ids (or id), old, and new.")
            }
            var ids: [String] = []
            if let raw = args["ids"] {
                guard let list = raw as? [Any], !list.isEmpty, list.count <= 100 else {
                    throw fail("invalid_ids", "ids must be an array of 1 to 100 note ids.")
                }
                ids = try list.map {
                    guard let s = $0 as? String else { throw fail("invalid_ids", "Each id must be a string.") }
                    return try noteIdentifier(s)
                }
            }
            if args["id"] != nil { ids.append(try noteID(args)) }
            guard !ids.isEmpty else { throw fail("missing_id", "Pass ids (or id) for the notes to change.") }
            guard let old = args["old"], let new = args["new"] else {
                throw fail("missing_tags", "replace needs old and new.")
            }
            var replaceArgs: [String: Any] = [
                "mode": "replace", "ids": ids, "old": try cleanTag(old), "new": try cleanTag(new),
            ]
            if let folderGuardValue { replaceArgs["folderIdentifier"] = folderGuardValue }
            return Request(
                action: "tags.change",
                args: replaceArgs,
                expectedHashes: try expectedHashes(args, for: ids)
            )
        }
    }

    private static func checklist(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "action", "id", "items", "done", "index", "text", "expectedContentHash", "linkify", "replace",
                "folderIdentifier", "folder_identifier", "dryRun", "dry_run", "revisionBefore", "revision_before",
            ]
        )
        let folderGuardValue = try folderGuard(args)
        let action = try oneOf(args, "action", ["get", "add", "set"])
        let id = try noteID(args)
        switch action {
        case "get":
            if args.count > 2 { throw fail("invalid_arguments", "get takes only id.") }
            return Request(action: "checklist.get", args: ["id": id])
        case "add":
            if args["index"] != nil || args["text"] != nil {
                throw fail(
                    "invalid_arguments",
                    "add takes id, items, and optionally done, replace, linkify, and expectedContentHash."
                )
            }
            var out: [String: Any] = [
                "id": id, "items": try checklistItems(args), "done": try bool(args, "done") ?? false,
            ]
            if try bool(args, "replace") == true { out["replace"] = true }
            if let linkify = try bool(args, "linkify") { out["linkify"] = linkify }
            if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
            let guardResult = try revisionGuard(args, for: id, what: "checklist change")
            if guardResult.dryRun { out["dryRun"] = true }
            return Request(action: "checklist.add", args: out, expectedHashes: guardResult.expected)
        default:
            if args["linkify"] != nil {
                throw fail("invalid_arguments", "linkify only applies to add.")
            }
            if args["replace"] != nil {
                throw fail("invalid_arguments", "replace only applies to add.")
            }
            if args["items"] != nil {
                throw fail(
                    "invalid_arguments",
                    "set takes id, done, index or text, and optionally expectedContentHash."
                )
            }
            guard let done = try bool(args, "done") else { throw fail("missing_done", "done is required for set.") }
            var out: [String: Any] = ["id": id, "done": done]
            let text = try string(args, "text", limit: maxChecklistItemLength)
            if let raw = args["index"], !(raw is NSNull) {
                guard text == nil else { throw fail("conflicting_item", "Pass index or text, not both.") }
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                    let n = Int(exactly: number), n >= 0, n < 10_000
                else {
                    throw fail("invalid_index", "index must be a whole number, counted from 0.")
                }
                out["index"] = n
            } else if let text {
                out["text"] = text
            } else {
                throw fail("missing_item", "Pass index (from 0) or text to say which item.")
            }
            if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
            let guardResult = try revisionGuard(args, for: id, what: "checklist change")
            if guardResult.dryRun { out["dryRun"] = true }
            return Request(action: "checklist.set", args: out, expectedHashes: guardResult.expected)
        }
    }

    /// The notes_table actions that change an existing table. They run as notes_edit's object edits.
    static let tableEditActions = ["append_rows", "insert_rows", "set_cell"]

    /// For an action that changes an existing table, the notes_edit call that makes the change; nil for get and create.
    static func tableEdit(_ args: [String: Any]) throws -> [String: Any]? {
        let action = try oneOf(args, "action", ["get", "create"] + tableEditActions)
        guard tableEditActions.contains(action) else { return nil }
        let common = [
            "action", "id", "table", "attachment", "expectedContentHash", "linkify", "dryRun", "dry_run",
            "folderIdentifier", "folder_identifier", "revisionBefore", "revision_before",
        ]
        let own: [String: [String]] = [
            "append_rows": ["rows"], "insert_rows": ["rows", "at"], "set_cell": ["row", "column", "text"],
        ]
        try reject(args, allowed: Set(common + (own[action] ?? [])))
        if action == "insert_rows", args["at"] == nil {
            throw fail("missing_at", "insert_rows needs at: the row the new rows go before, from 0.")
        }
        var edit: [String: Any] = ["op": action == "set_cell" ? "set_cell" : "insert_rows"]
        for key in ["table", "attachment", "rows", "at", "row", "column", "text"] where args[key] != nil {
            edit[key] = args[key]
        }
        if edit["table"] == nil, edit["attachment"] == nil { edit["table"] = 0 }
        var out: [String: Any] = ["id": try noteID(args), "edits": [edit]]
        // The edit's own guards ride along: a dry run's revisionBefore (which also binds the
        // table), and the folder guard, are checked by notes_edit as it checks them itself.
        for key in [
            "expectedContentHash", "linkify", "dryRun", "dry_run", "folderIdentifier", "folder_identifier",
            "revisionBefore", "revision_before",
        ] where args[key] != nil { out[key] = args[key] }
        return out
    }

    /// The folder a guarded write must still find the note in, under either spelling.
    private static func folderGuard(_ args: [String: Any]) throws -> String? {
        let camel = try string(args, "folderIdentifier", limit: 500)
        let snake = try string(args, "folder_identifier", limit: 500)
        if let camel, let snake, camel.caseInsensitiveCompare(snake) != .orderedSame {
            throw fail("invalid_arguments", "Pass folderIdentifier or folder_identifier, not both.")
        }
        return camel ?? snake
    }

    private static func storedTranscript(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "attachmentIdentifier"])
        var out: [String: Any] = ["id": try noteID(args)]
        if let attachment = try string(args, "attachmentIdentifier", limit: 200) {
            out["attachmentIdentifier"] = attachment
        }
        return Request(action: "transcript.get", args: out)
    }

    private static func listDrawings(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "attachmentIdentifier"])
        var out: [String: Any] = ["id": try noteID(args)]
        if let attachment = try string(args, "attachmentIdentifier", limit: 200) {
            out["attachmentIdentifier"] = attachment
        }
        return Request(action: "drawing.get", args: out)
    }

    /// The drawings read shaped as the engine's `drawing` and `paper` commands
    /// shape theirs: each entry that carries strokes gains its SVG, and the
    /// note gains one `svg` joining those documents in body order ("" when
    /// none does) with `drawingCount`. An entry the bridge could not read as
    /// vector keeps its error and contributes no SVG; a Paper fallback image
    /// is never rendered as if it were vector. Pure.
    static func drawingsWithSVG(_ result: [String: Any]) -> [String: Any] {
        var out = result
        let raw = result["drawings"] as? [[String: Any]] ?? []
        var documents: [String] = []
        var entries: [[String: Any]] = []
        for var entry in raw {
            if let strokes = entry["strokes"] as? [Any], !strokes.isEmpty {
                let svg = NotesDrawingSVG.svg(drawing: entry)
                entry["svg"] = svg
                documents.append(svg)
            }
            entries.append(entry)
        }
        out["drawings"] = entries
        out["svg"] = NotesDrawingSVG.joinedSVG(documents: documents)
        out["drawingCount"] = entries.count
        return out
    }

    // MARK: - Sync nudge and push

    static let maxSyncTimeoutSeconds = 600

    /// Whole seconds under `key`: the default when absent, refused when not a whole number in `range`.
    private static func wholeSeconds(
        _ args: [String: Any],
        _ key: String,
        default fallback: Int,
        range: ClosedRange<Int>
    ) throws -> Int {
        guard let raw = args[key], !(raw is NSNull) else { return fallback }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let value = Int(exactly: number), range.contains(value)
        else {
            throw fail(
                "invalid_\(key)",
                "\(key) must be a whole number of seconds from \(range.lowerBound) to \(range.upperBound)."
            )
        }
        return value
    }

    /// The explicit sync nudge's arguments: optional `ids` to scope it to, `timeout` (the whole wait for
    /// uploads, default 120 seconds) and `wait` (the pause after touching before the first recheck, the
    /// engine's `--wait`, default 3 seconds).
    static func syncNudgeOptions(_ args: [String: Any]) throws -> NotesUploadNudge.SyncNudgeOptions {
        try reject(args, allowed: ["ids", "timeout", "wait"])
        var options = NotesUploadNudge.SyncNudgeOptions()
        options.timeout = .seconds(
            try wholeSeconds(args, "timeout", default: 120, range: 1 ... maxSyncTimeoutSeconds)
        )
        options.wait = .seconds(try wholeSeconds(args, "wait", default: 3, range: 0 ... 60))
        if let raw = args["ids"], !(raw is NSNull) {
            guard let list = raw as? [Any], !list.isEmpty, list.count <= 200 else {
                throw fail("invalid_ids", "ids must be an array of 1 to 200 note ids.")
            }
            var seen = Set<String>()
            var ids: [String] = []
            for item in list {
                guard let text = item as? String else { throw fail("invalid_ids", "Each id must be a string.") }
                let id = try noteIdentifier(text)
                if seen.insert(id.lowercased()).inserted { ids.append(id) }
            }
            options.ids = ids
        }
        return options
    }

    /// The longest wait a phone caller may ask the sync push for, per wait (quit, relaunch, one
    /// folder): three waits at the cap fit a phone call's budget, where the requested timeout
    /// alone could outlast it and leave the call cancelled with Notes quit.
    static let phoneSyncPushTimeoutCap: Duration = .seconds(15)
    /// The longest whole wait a phone caller may ask the sync nudge for.
    static let phoneSyncNudgeTimeoutCap: Duration = .seconds(40)

    /// Whether this call came from a phone: a Siri-confirmed change, or a client named as the
    /// paired phone or the iOS app names itself. The name is the caller's own claim, so this is
    /// only ever used to shorten a wait, never to allow more.
    static var isPhoneCaller: Bool {
        ToolCallContext.siriConfirmed
            || ToolCallContext.clientName?.hasPrefix("Siri on ") == true
            || ToolCallContext.clientName == "iMCP iOS"
    }

    /// The sync push's arguments: `timeout` bounds each wait (for Notes to quit, to relaunch, and for
    /// a verified folder to be adopted); `verifyFolder` or `verifyFolders` names the saved folders to
    /// verify after the relaunch, by identifier, exact name, or path; `account` scopes a name or path.
    struct SyncPushArguments {
        var timeout: Duration = .seconds(60)
        var verifyFolders: [String] = []
        var account: String?
    }

    static func syncPushArguments(_ args: [String: Any]) throws -> SyncPushArguments {
        try reject(args, allowed: ["timeout", "verifyFolder", "verifyFolders", "account"])
        var parsed = SyncPushArguments()
        parsed.timeout = .seconds(
            try wholeSeconds(args, "timeout", default: 60, range: 1 ... maxSyncTimeoutSeconds)
        )
        let single = try string(args, "verifyFolder")
        var folders: [String] = []
        if let raw = args["verifyFolders"], !(raw is NSNull) {
            guard let list = raw as? [Any], !list.isEmpty, list.count <= 200 else {
                throw fail(
                    "invalid_verifyFolders",
                    "verifyFolders must be an array of 1 to 200 folder identifiers, names, or paths."
                )
            }
            for item in list {
                guard let text = item as? String else {
                    throw fail("invalid_verifyFolders", "Each entry in verifyFolders must be a string.")
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 500 else {
                    throw fail(
                        "invalid_verifyFolders",
                        "Each entry in verifyFolders must be a non-empty folder identifier, name, or path of at most 500 characters."
                    )
                }
                folders.append(trimmed)
            }
        }
        if single != nil,
            let raw = args["verifyFolders"], !(raw is NSNull)
        {
            throw fail("invalid_arguments", "Pass verifyFolder or verifyFolders, not both.")
        }
        if let single { folders = [single] }
        parsed.account = try string(args, "account")
        guard parsed.account == nil || !folders.isEmpty else {
            throw fail("invalid_arguments", "account only applies with verifyFolder or verifyFolders.")
        }
        var seen = Set<String>()
        parsed.verifyFolders = folders.filter { seen.insert($0.lowercased()).inserted }
        return parsed
    }

    // MARK: - Smart folders

    static let maxSmartFolderQueryLength = 100_000

    /// A smart-folder query as JSON text, given as the object itself or as its text, under
    /// either spelling. Both forms are stored as the same sorted-keys text; anything that is
    /// not a JSON object is refused here, and the bridge checks the query's shape and lets
    /// NotesShared itself judge the rest.
    private static func smartFolderQueryText(_ args: [String: Any], camel: String, snake: String, required: Bool) throws
        -> String?
    {
        var texts: [String] = []
        for key in [camel, snake] {
            guard let raw = args[key], !(raw is NSNull) else { continue }
            let object: [String: Any]
            if let text = raw as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw fail("invalid_\(camel)", "\(camel) must not be empty.") }
                guard trimmed.count <= maxSmartFolderQueryLength else {
                    throw fail("invalid_\(camel)", "\(camel) can be at most \(maxSmartFolderQueryLength) characters.")
                }
                guard let data = trimmed.data(using: .utf8),
                    let parsed = try? JSONSerialization.jsonObject(with: data),
                    let dictionary = parsed as? [String: Any]
                else { throw fail("invalid_\(camel)", "\(camel) must be a JSON object.") }
                object = dictionary
            } else if let dictionary = raw as? [String: Any] {
                object = dictionary
            } else {
                throw fail("invalid_\(camel)", "\(camel) must be a JSON object or its JSON text.")
            }
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
                throw fail("invalid_\(camel)", "\(camel) must be a JSON object.")
            }
            texts.append(String(decoding: data, as: UTF8.self))
        }
        if let first = texts.first {
            guard texts.allSatisfy({ $0 == first }) else {
                throw fail("invalid_arguments", "Pass \(camel) or \(snake), not both.")
            }
            return first
        }
        if required { throw fail("missing_\(camel)", "\(camel) is required.") }
        return nil
    }

    /// One string under two spellings, both given and disagreeing refuses.
    private static func aliasedSmartString(_ args: [String: Any], _ keys: [String], limit: Int = 500) throws -> String?
    {
        var values: [String] = []
        for key in keys {
            if let value = try string(args, key, limit: limit) { values.append(value) }
        }
        guard let first = values.first else { return nil }
        guard values.allSatisfy({ $0 == first }) else {
            throw fail("invalid_arguments", "Pass \(keys.joined(separator: " or ")), not conflicting values.")
        }
        return first
    }

    /// Creates a smart folder, or repairs one by title under repairExisting guarded by the
    /// query it must still have, as the engine's smart-folder create takes them. There is no
    /// folder guard: the account or parent given here is where the bridge looks, in the same call.
    private static func createSmartFolder(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "title", "name", "queryJSON", "query_json", "account", "parent",
                "repairExisting", "repair_existing", "ifCurrentQueryJSON", "if_current_query_json",
            ]
        )
        guard let title = try aliasedSmartString(args, ["title", "name"]) else {
            throw fail("missing_title", "title is required.")
        }
        guard !title.contains("\n"), !title.contains("\r") else {
            throw fail("invalid_title", "title must be one line.")
        }
        let account = try string(args, "account", limit: 500)
        let parent = try string(args, "parent", limit: 2000)
        if account != nil, parent != nil {
            throw fail("invalid_arguments", "Pass account or parent, not both.")
        }
        let queryJSON = try smartFolderQueryText(args, camel: "queryJSON", snake: "query_json", required: true)!
        let repairExisting = try appendFlag(args, "repairExisting", "repair_existing")
        let ifCurrent = try smartFolderQueryText(
            args,
            camel: "ifCurrentQueryJSON",
            snake: "if_current_query_json",
            required: false
        )
        if repairExisting != (ifCurrent != nil) {
            throw fail(
                "invalid_arguments",
                "repairExisting and ifCurrentQueryJSON must be provided together."
            )
        }
        var out: [String: Any] = ["title": title, "queryJSON": queryJSON]
        if let account { out["account"] = account }
        if let parent { out["parent"] = parent }
        if repairExisting, let ifCurrent {
            out["repairExisting"] = true
            out["ifCurrentQueryJSON"] = ifCurrent
        }
        return Request(action: "smartfolder.create", args: out)
    }

    /// The guarded two-step smart-folder delete: dryRun plans and returns revisionBefore,
    /// and the apply must send it back with the same title, query, account, and parent guards.
    private static func deleteSmartFolder(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "identifier", "id", "ifTitle", "if_title", "ifCurrentQueryJSON", "if_current_query_json",
                "ifAccountIdentifier", "if_account_identifier", "ifParentIdentifier", "if_parent_identifier",
                "ifRoot", "if_root", "dryRun", "dry_run", "ifRevision", "if_revision",
            ]
        )
        guard let identifier = try aliasedSmartString(args, ["identifier", "id"], limit: 1000) else {
            throw fail(
                "missing_identifier",
                "identifier is required: the smart folder's @id from notes_smart_folders."
            )
        }
        guard let ifTitle = try aliasedSmartString(args, ["ifTitle", "if_title"]) else {
            throw fail(
                "missing_ifTitle",
                "ifTitle is required: the folder's current title, as notes_smart_folders shows it."
            )
        }
        guard
            let ifCurrent = try smartFolderQueryText(
                args,
                camel: "ifCurrentQueryJSON",
                snake: "if_current_query_json",
                required: true
            )
        else {
            throw fail("missing_ifCurrentQueryJSON", "ifCurrentQueryJSON is required.")
        }
        guard
            let ifAccount = try aliasedSmartString(args, ["ifAccountIdentifier", "if_account_identifier"], limit: 1000)
        else {
            throw fail(
                "missing_ifAccountIdentifier",
                "ifAccountIdentifier is required: the account identifier (@id from notes_accounts) for the account notes_smart_folders names."
            )
        }
        let ifParent = try aliasedSmartString(args, ["ifParentIdentifier", "if_parent_identifier"], limit: 1000)
        let ifRoot = try appendFlag(args, "ifRoot", "if_root")
        if ifRoot, ifParent != nil {
            throw fail("invalid_arguments", "Pass ifRoot or ifParentIdentifier, not both.")
        }
        guard ifRoot || ifParent != nil else {
            throw fail(
                "missing_ifParentIdentifier",
                "Pass ifParentIdentifier, or ifRoot when the smart folder is at the account root."
            )
        }
        let dryRun = try appendFlag(args, "dryRun", "dry_run")
        let ifRevision = try aliasedSmartString(args, ["ifRevision", "if_revision"], limit: 1024)
        if dryRun, ifRevision != nil {
            throw fail("invalid_arguments", "ifRevision is apply-only; remove it from the dry-run.")
        }
        guard dryRun || ifRevision != nil else {
            throw fail(
                "missing_ifRevision",
                "Applying a delete requires ifRevision from a matching dry-run. Run with dryRun first."
            )
        }
        let parentGuard: Any = ifRoot ? NSNull() : ifParent!
        var out: [String: Any] = [
            "identifier": identifier,
            "ifTitle": ifTitle,
            "ifCurrentQueryJSON": ifCurrent,
            "ifAccountIdentifier": ifAccount,
            "ifParentIdentifier": parentGuard,
            "dryRun": dryRun,
        ]
        if let ifRevision { out["ifRevision"] = ifRevision }
        return Request(action: "smartfolder.delete", args: out)
    }

    private static func table(_ args: [String: Any]) throws -> Request {
        if let edit = try tableEdit(args) {
            // Checked here as notes_edit checks it; run() hands it to notes_edit.
            _ = try NotesEdit.parse(edit)
            return Request(action: "table.edit", args: edit)
        }
        try reject(
            args,
            allowed: [
                "action", "id", "rows", "expectedContentHash", "linkify", "folderIdentifier", "folder_identifier",
                "dryRun", "dry_run", "revisionBefore", "revision_before",
            ]
        )
        let action = try oneOf(args, "action", ["get", "create"])
        let id = try noteID(args)
        let folderGuardValue = try folderGuard(args)
        if action == "get" {
            try refuseRevisionGuard(args, "get changes nothing, so it takes no dryRun or revisionBefore.")
            if args["rows"] != nil || args["expectedContentHash"] != nil || args["linkify"] != nil
                || folderGuardValue != nil
            {
                throw fail("invalid_arguments", "get takes only id.")
            }
            return Request(action: "table.get", args: ["id": id])
        }
        var out: [String: Any] = ["id": id, "rows": try tableRows(args)]
        if let linkify = try bool(args, "linkify") { out["linkify"] = linkify }
        if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
        let guardResult = try revisionGuard(args, for: id, what: "table create")
        if guardResult.dryRun { out["dryRun"] = true }
        return Request(action: "table.create", args: out, expectedHashes: guardResult.expected)
    }

    /// The target folder a section link into another note must still find that note in, under
    /// either spelling.
    private static func targetFolderGuard(_ args: [String: Any]) throws -> String? {
        let camel = try string(args, "targetFolderIdentifier", limit: 500)
        let snake = try string(args, "target_folder_identifier", limit: 500)
        if let camel, let snake, camel.caseInsensitiveCompare(snake) != .orderedSame {
            throw fail("invalid_arguments", "Pass targetFolderIdentifier or target_folder_identifier, not both.")
        }
        return camel ?? snake
    }

    private static func link(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "action", "id", "target", "label", "expectedContentHash", "url", "card", "folderIdentifier",
                "folder_identifier", "afterMatch", "dryRun", "dry_run", "revisionBefore", "revision_before",
                "heading", "paragraphId", "position", "clearExistingSectionLinks",
                "targetFolderIdentifier", "target_folder_identifier",
            ]
        )
        let action = try oneOf(args, "action", ["get", "list", "insert", "insert_url", "insert_section"])
        let id = try noteID(args)
        let folderGuardValue = try folderGuard(args)
        switch action {
        case "get", "list":
            try refuseRevisionGuard(args, "\(action) changes nothing, so it takes no dryRun or revisionBefore.")
            if args["target"] != nil || args["label"] != nil || args["expectedContentHash"] != nil
                || args["url"] != nil || args["card"] != nil || folderGuardValue != nil
                || args["afterMatch"] != nil || args["heading"] != nil || args["paragraphId"] != nil
                || args["position"] != nil || args["clearExistingSectionLinks"] != nil
                || args["targetFolderIdentifier"] != nil || args["target_folder_identifier"] != nil
            {
                throw fail("invalid_arguments", "\(action) takes only id.")
            }
            return Request(action: action == "get" ? "link.get" : "link.list", args: ["id": id])
        case "insert_url":
            if args["target"] != nil {
                throw fail(
                    "invalid_arguments",
                    "insert_url takes id, url, and optionally card, label, and expectedContentHash."
                )
            }
            try refuseSectionKeys(args, action: "insert_url")
            guard let address = try string(args, "url", required: true, limit: NotesLinkCards.maxURLLength),
                let url = NotesLinkCards.validatedURL(address)
            else {
                throw fail("invalid_url", "url must be an http or https address, such as https://example.com/page.")
            }
            let card = try bool(args, "card") ?? true
            var out: [String: Any] = ["id": id, "url": url.absoluteString, "card": card]
            if let label = try string(args, "label", limit: 200) {
                guard !label.contains("\n") else { throw fail("invalid_label", "label must be one line.") }
                out["label"] = label
            }
            if let afterMatch = try string(args, "afterMatch", limit: 4096) {
                guard !card else {
                    throw fail(
                        "invalid_arguments",
                        "afterMatch works with a plain link (card: false); a link card goes at the end of the note."
                    )
                }
                out["afterMatch"] = afterMatch
            }
            if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
            let guardResult = try revisionGuard(args, for: id, what: "link change")
            if guardResult.dryRun { out["dryRun"] = true }
            return Request(action: "link.url", args: out, expectedHashes: guardResult.expected)
        case "insert_section":
            return try sectionLink(args, id: id, folderGuardValue: folderGuardValue)
        default:
            if args["url"] != nil || args["card"] != nil {
                throw fail("invalid_arguments", "insert takes id and target. Use insert_url for a web address.")
            }
            try refuseSectionKeys(args, action: "insert")
            var out: [String: Any] = ["id": id, "target": try noteID(args, "target")]
            if let label = try string(args, "label", limit: 200) {
                guard !label.contains("\n") else { throw fail("invalid_label", "label must be one line.") }
                out["label"] = label
            }
            if let afterMatch = try string(args, "afterMatch", limit: 4096) { out["afterMatch"] = afterMatch }
            if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
            let guardResult = try revisionGuard(args, for: id, what: "link change")
            if guardResult.dryRun { out["dryRun"] = true }
            return Request(action: "link.insert", args: out, expectedHashes: guardResult.expected)
        }
    }

    /// The section-link keys, refused where they do not belong: a note chip (`insert`) and a web
    /// link (`insert_url`) take a target or an address, not a heading, a position, or another
    /// note's folder.
    private static func refuseSectionKeys(_ args: [String: Any], action: String) throws {
        if args["heading"] != nil || args["paragraphId"] != nil || args["position"] != nil
            || args["clearExistingSectionLinks"] != nil || args["targetFolderIdentifier"] != nil
            || args["target_folder_identifier"] != nil
        {
            throw fail(
                "invalid_arguments",
                "\(action) takes no heading, paragraphId, position, clearExistingSectionLinks, or target folder. Use insert_section for a section link."
            )
        }
    }

    /// A section-link chip: a chip into this note (or another, with its folder) naming one
    /// heading or paragraph of the target, at the end or below the title, first removing the
    /// note's existing section links when asked. Neither heading nor paragraphId names the
    /// target's first heading. The guarded two-step rides along as on the other link changes.
    private static func sectionLink(
        _ args: [String: Any],
        id: String,
        folderGuardValue: String?
    ) throws -> Request {
        if args["url"] != nil || args["card"] != nil || args["label"] != nil {
            throw fail(
                "invalid_arguments",
                "insert_section takes id and optionally target, heading or paragraphId, position, and clearExistingSectionLinks. Use insert and insert_url for those links."
            )
        }
        if args["afterMatch"] != nil {
            throw fail(
                "invalid_arguments",
                "insert_section takes no afterMatch; position says where the chip goes."
            )
        }
        let heading = try string(args, "heading", limit: 4096)
        let paragraphText = try string(args, "paragraphId", limit: 64)
        if heading != nil, paragraphText != nil {
            throw fail("invalid_arguments", "Pass heading or paragraphId, not both.")
        }
        var paragraphID: String?
        if let paragraphText {
            guard UUID(uuidString: paragraphText) != nil else {
                throw fail("invalid_paragraphId", "paragraphId must be a paragraph UUID.")
            }
            paragraphID = paragraphText
        }
        let position: String
        switch try string(args, "position", limit: 32)?.lowercased() {
        case nil, "end": position = "end"
        case "below_title", "belowtitle": position = "belowTitle"
        default:
            throw fail("invalid_position", "position must be end or below_title.")
        }
        let targetFolder = try targetFolderGuard(args)
        var out: [String: Any] = ["id": id, "position": position]
        if args["target"] != nil {
            let target = try noteID(args, "target")
            out["target"] = target
            // As the engine's preview refuses: a link into another note names its folder. Only
            // UUID against UUID can be told apart here; mixed id forms are the bridge's to tell.
            if targetFolder == nil, UUID(uuidString: id) != nil, UUID(uuidString: target) != nil,
                id.caseInsensitiveCompare(target) != .orderedSame
            {
                throw fail(
                    "invalid_arguments",
                    "targetFolderIdentifier is required for a section link into another note."
                )
            }
        } else if targetFolder != nil {
            throw fail(
                "invalid_arguments",
                "targetFolderIdentifier goes with target, for a link into another note."
            )
        }
        if let heading { out["heading"] = heading }
        if let paragraphID { out["paragraphId"] = paragraphID }
        if try bool(args, "clearExistingSectionLinks") == true { out["clearExistingSectionLinks"] = true }
        if let targetFolder { out["targetFolderIdentifier"] = targetFolder }
        if let folderGuardValue { out["folderIdentifier"] = folderGuardValue }
        let guardResult = try revisionGuard(args, for: id, what: "section link")
        if guardResult.dryRun { out["dryRun"] = true }
        return Request(action: "link.section", args: out, expectedHashes: guardResult.expected)
    }

    // MARK: - Responses

    /// Reads the bridge's JSON reply: the result object, or a thrown error that carries its code.
    static func parse(response text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ok = object["ok"] as? Bool
        else {
            throw fail("bridge_failed", "The NotesShared bridge returned something unreadable.")
        }
        if ok { return object["result"] as? [String: Any] ?? [:] }
        let error = object["error"] as? [String: Any]
        throw fail(
            error?["code"] as? String ?? "bridge_failed",
            error?["message"] as? String ?? "The NotesShared bridge failed."
        )
    }

    /// Whether a write read back as intended. A result without `verified` counts as unverified.
    static func isVerified(_ result: [String: Any]) -> Bool {
        (result["verified"] as? Bool) == true
    }

    /// The result as clients see it: the bridge's fields, `verified` always present on writes,
    /// and a warning when the readback did not confirm the change.
    static func shape(_ result: [String: Any], isWrite: Bool) -> [String: Any] {
        var out = result
        guard isWrite else { return out }
        let verified = isVerified(result)
        out["verified"] = verified
        if !verified {
            out["warning"] =
                "Notes accepted the change, but reading it back did not confirm it. Check the note in Notes before relying on it."
        }
        return out
    }

    /// What a value that could not be read is reported as, in place of a guess.
    static let unknown = "unknown"

    /// A count from the bridge, or "unknown" when the bridge could not read it.
    static func countOrUnknown(_ value: Any?) -> Any {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.intValue >= 0 {
            return number.intValue
        }
        return unknown
    }

    private static func boolOrUnknown(_ value: Any?) -> Any {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
        return unknown
    }

    /// A note's upload state as Notes holds it locally. Read only; nothing here asks Notes to sync.
    ///
    /// `uploadPending` is true when the note or any attachment waits for upload, false only when both are known to
    /// be settled, and "unknown" otherwise. A client can poll a read (`notes_structure`) until it is false.
    static func cloudSync(from value: Any?) -> [String: Any] {
        let raw = value as? [String: Any] ?? [:]
        let note = boolOrUnknown(raw["notePending"])
        let attachments = countOrUnknown(raw["attachmentsPending"])
        var pending: Any = unknown
        let noteIsPending = note as? Bool, attachmentCount = attachments as? Int
        if noteIsPending == true || (attachmentCount ?? 0) > 0 {
            pending = true
        } else if noteIsPending == false, attachmentCount == 0 {
            pending = false
        }
        return [
            "notePending": note,
            "attachmentsPending": attachments,
            "everPushed": boolOrUnknown(raw["everPushed"]),
            "inICloudAccount": boolOrUnknown(raw["inICloudAccount"]),
            "uploadPending": pending,
        ]
    }

    /// How many notes wait to upload, per account, as Notes holds it on this Mac. Read only; nothing here asks
    /// Notes to sync. Needs Private Notes features, and throws when they are off.
    ///
    /// Each account has `notes` (counted), `uploadPending` (notes whose own change or an attachment waits to
    /// upload), `notePending`, `attachmentsPending` (a count of attachments), and `unknown` (notes whose state
    /// couldn't be read and that no pending state already counted). `truncated` is true when the library was
    /// larger than one call reads, so the counts are of the first notes only.
    static func syncStatus(
        defaults: UserDefaults = .standard,
        bridge: Bridge = NotesPrivate.perform
    ) async throws -> [String: Any] {
        guard isEnabled(defaults: defaults) else { throw fail("private_disabled", disabledMessage) }
        let result = try await bridge(Request(action: "sync.status", args: [:]))
        let raw = result["accounts"] as? [[String: Any]] ?? []
        var totals = ["notes": 0, "uploadPending": 0, "notePending": 0, "attachmentsPending": 0, "unknown": 0]
        let accounts: [[String: Any]] = raw.compactMap { row in
            guard let name = row["account"] as? String else { return nil }
            var shaped: [String: Any] = ["account": name]
            for key in totals.keys.sorted() {
                let count = (countOrUnknown(row[key]) as? Int) ?? 0
                shaped[key] = count
                totals[key, default: 0] += count
            }
            return shaped
        }
        return [
            "accounts": accounts,
            "total": totals,
            "truncated": (result["truncated"] as? Bool) ?? false,
        ]
    }

    /// The bridge's status check shaped as the engine's doctor and capabilities reports shaped theirs,
    /// so the widget draws `notes_status` the way it drew those. Pure.
    static func statusReport(_ bridge: [String: Any], privateEnabled: Bool) -> [String: Any] {
        let missing = bridge["missingSelectors"] as? [String] ?? []
        let storeOpen = bridge["storeOpen"] as? Bool ?? false
        let ready = storeOpen && missing.isEmpty
        func feature(_ available: Bool, _ reason: String? = nil) -> [String: Any] {
            var entry: [String: Any] = ["available": available]
            if let reason { entry["reason"] = reason }
            return entry
        }
        let privateReason = privateEnabled ? nil : "Private Notes features are off."
        let bridgeReason = ready ? nil : "Some private selectors are missing on this macOS version."
        return [
            "store": ["readable": storeOpen, "schemaOk": missing.isEmpty],
            "helpers": [
                "bridge": ["ready": storeOpen],
                "private": ["ready": privateEnabled && ready],
            ],
            "features": [
                "coreDeepWrites": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                "nativeTags": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                "smartFolders": feature(true),
                "paragraphLinks": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                "sectionLinkChips": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                // insert_drawing writes with PencilKit and Notes' Paper/classic drawing
                // attachments, and its SVG analysis is the analyzer in NotesEditPlan.
                // Reading back is native too: notes_list_drawings decodes classic
                // drawings from their stored PKDrawing and Paper attachments through
                // NotesShared's drawings helper, which carries strokes but no Paper
                // shapes (strokes-only), so vector decode is reported available and a
                // Paper attachment with no readable strokes says raster-fallback
                // instead of borrowing its preview image.
                "paperAuthoring": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                "paperRasterRead": feature(
                    false,
                    "Paper fallback images are not surfaced by notes_list_drawings; it reads vector strokes instead."
                ),
                "paperVectorDecode": feature(privateEnabled && ready, privateReason ?? bridgeReason),
                "paperSVGAnalysis": feature(privateEnabled && ready, privateReason ?? bridgeReason),
            ],
            "os": bridge["os"] ?? "",
            "notes": bridge["notes"] ?? 0,
            "missingSelectors": missing,
        ]
    }

    /// The actions that only read, for each private tool that also changes things.
    /// They stay available while "Allow tools that make changes" is off.
    static let readActions: [String: [String]] = [
        "notes_native_tags": ["list"],
        "notes_checklist": ["get"],
        "notes_table": ["get"],
        "notes_link": ["get", "list"],
    ]

    /// Which tool calls change something. Reads (`get`, `list`, structure) do not.
    /// Anything else does, so a missing or unknown action counts as a change.
    static func isWrite(tool: String, arguments args: [String: Any]) -> Bool {
        if tool == "notes_structure" || tool == "notes_status" || tool == "notes_stored_transcript"
            || tool == "notes_list_drawings"
        {
            return false
        }
        // A dry run of notes_edit plans and previews the edit and writes nothing.
        if tool == NotesEdit.toolName
            || (tool == "notes_table"
                && tableEditActions.contains(
                    (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                ))
        {
            // notes_edit also takes the engine's dry_run spelling, and the table edits do too now.
            return !isUnambiguousDryRun(args)
        }
        // A dry run of the smart-folder delete, rich append, or guarded organize writes previews and writes nothing.
        if tool == "notes_delete_smart_folder" || tool == "notes_append_rich"
            || NotesOrganizeTools.dryRunWriteToolNames.contains(tool)
        {
            return !isUnambiguousDryRun(args)
        }
        // A dry run of a guarded one-note change previews it and writes nothing, as notes_edit's
        // does: tags add/remove, checklist add/set, table create, the link changes, and pin.
        let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let dryRunActions: [String: Set<String>] = [
            "notes_native_tags": ["add", "remove"],
            "notes_checklist": ["add", "set"],
            "notes_table": ["create"],
            "notes_link": ["insert", "insert_url", "insert_section"],
        ]
        if tool == "notes_pin" || dryRunActions[tool]?.contains(action) == true {
            if isUnambiguousDryRun(args) { return false }
        }
        // The action as validation reads it, so this check and the bridge act on the same value.
        guard let reads = readActions[tool],
            let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return true }
        return !reads.contains(action)
    }

    /// True only when `dryRun` and/or `dry_run` unambiguously ask for a dry run.
    /// Conflicting aliases or non-boolean values fail closed (classify as a write).
    private static func isUnambiguousDryRun(_ args: [String: Any]) -> Bool {
        var resolved: Bool?
        for key in ["dryRun", "dry_run"] {
            guard let raw = args[key] else { continue }
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
            let value = flag.boolValue
            if let existing = resolved, existing != value { return false }
            resolved = value
        }
        return resolved == true
    }

    // MARK: - Calling the bridge

    private static let queue = DispatchQueue(label: "com.amesconsulting.imcp.notesshared", qos: .userInitiated)

    /// Runs one request on a private serial queue and returns the parsed result.
    /// The caller can cancel, and a bridge that never answers times out: the
    /// serial queue stays wedged behind a hung call either way, but the
    /// caller is freed with an honest error instead of hanging forever.
    static func perform(_ request: Request) async throws -> [String: Any] {
        guard let bridge = NSClassFromString("IMCPNotesSharedBridge") as AnyObject? else {
            throw fail("bridge_missing", "This build of iMCP+ does not include the NotesShared bridge.")
        }
        let json = request.json
        let holder = BridgeResumeHolder()
        return try await withTaskCancellationHandler {
            let reply: String = try await withCheckedThrowingContinuation { continuation in
                let box = BridgeResumeBox(continuation)
                guard holder.store(box) else {
                    box.resume(throwing: CancellationError())
                    return
                }
                let watchdog = Task {
                    try? await Task.sleep(for: .seconds(120))
                    box.resume(
                        throwing: fail(
                            "bridge_timeout",
                            "NotesShared did not answer within 120 seconds. iMCP+ may have wedged against Notes; restart iMCP+ and Notes, then try again."
                        )
                    )
                }
                box.setWatchdog(watchdog)
                queue.async {
                    // perform: returns an alloc-init string which the Swift
                    // perform wrapper autoreleases into the active pool:
                    // drain promptly and copy the bytes out while the NSString
                    // is still alive. A bridged Swift string can share the
                    // NSString buffer, so using it after drain is a UAF.
                    let reply: String = autoreleasepool {
                        let unmanaged = bridge.perform(Selector(("perform:")), with: json)
                        return (unmanaged?.takeUnretainedValue() as? NSString)
                            .flatMap { $0.utf8String }
                            .map { String(cString: $0) } ?? ""
                    }
                    box.resume(returning: reply)
                }
            }
            return try parse(response: reply)
        } onCancel: {
            holder.cancel()?.resume(throwing: CancellationError())
        }
    }

    /// One bridge continuation, resumed exactly once by whichever of the
    /// result, the cancellation, or the watchdog gets there first.
    private final class BridgeResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var watchdog: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }

        func setWatchdog(_ task: Task<Void, Never>) {
            lock.lock()
            let alreadyDone = continuation == nil
            if !alreadyDone { watchdog = task }
            lock.unlock()
            if alreadyDone { task.cancel() }
        }

        func resume(returning value: String) { take()?.resume(returning: value) }

        func resume(throwing error: Error) { take()?.resume(throwing: error) }

        private func take() -> CheckedContinuation<String, Error>? {
            lock.lock()
            let taken = continuation
            let task = watchdog
            continuation = nil
            watchdog = nil
            lock.unlock()
            task?.cancel()
            return taken
        }
    }

    /// Hands the resume box to the cancellation handler, which is registered
    /// before the continuation exists.
    private final class BridgeResumeHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: BridgeResumeBox?
        private var cancelled = false

        /// Returns `false` if cancellation already fired before `box` was stored.
        func store(_ box: BridgeResumeBox) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            stored = box
            return true
        }

        func cancel() -> BridgeResumeBox? {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            return stored
        }
    }

    /// What carries a request to the bridge: `perform`, or a stand-in in tests.
    typealias Bridge = (Request) async throws -> [String: Any]

    /// Ties a write to the text that the caller read, and returns the request that the bridge
    /// refuses once that text has changed.
    ///
    /// The content hash is of the plain text that the Notes app's scripting reports (`notes_get`),
    /// which the bridge can't compute. So each note takes three steps, in this order: the bridge
    /// gives a revision of the saved note, the caller's hash is checked through scripting, and the
    /// bridge makes the change only while the note still has that revision, checked in the Core Data
    /// context that writes it. A change at any point after the caller's read fails one of the checks.
    static func holdingRevisions(
        _ request: Request,
        bridge: Bridge,
        runner: any NotesScriptRunning
    ) async throws -> Request {
        guard !request.expectedHashes.isEmpty else { return request }
        var revisions: [String: String] = [:]
        for (note, hash) in request.expectedHashes.sorted(by: { $0.key < $1.key }) {
            let read = try await bridge(Request(action: "revision", args: ["id": note]))
            guard let scriptID = read["id"] as? String, let revision = read["revision"] as? String else {
                throw fail("bridge_failed", "The NotesShared bridge gave no revision of the note.")
            }
            let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
            try NotesContentHash.requireCurrent(current, expected: hash)
            revisions[note] = revision
        }
        var args = request.args
        args["expectedRevisions"] = revisions
        return Request(action: request.action, args: args)
    }

    /// A dry run of the rich append: writes nothing and returns the revisionBefore token for the
    /// real append, binding the note, the folder it is in, and a hash of its text. The bridge
    /// revision (the same read `holdingRevisions` takes) resolves the note to the Notes app's id
    /// for the scripting read that gives the folder and the hash, and a folderIdentifier the
    /// caller named is checked here as the bridge checks it in the writing call.
    private static func appendPreview(
        _ request: Request,
        bridge: Bridge,
        runner: any NotesScriptRunning
    ) async throws -> [String: Any] {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The append preview lost the note's id.")
        }
        let read = try await bridge(Request(action: "revision", args: ["id": id]))
        guard let scriptID = read["id"] as? String, read["revision"] as? String != nil else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the note.")
        }
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        if current.isPasswordProtected {
            throw fail(
                "note_locked",
                "That note is password protected, so its contents cannot be read."
            )
        }
        if let folder = request.args["folderIdentifier"] as? String {
            let known = [current.folderID, read["folderIdentifier"] as? String, read["folderId"] as? String]
                .compactMap { $0 }
            guard known.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) else {
                throw fail(
                    "folder_changed",
                    "The note is not in folder \(folder). Nothing was written."
                )
            }
        }
        var result: [String: Any] = [
            "id": scriptID,
            "name": current.title,
            "title": current.title,
            "dryRun": true,
            "revisionBefore": encodeMoveRevision(
                MoveRevision(note: scriptID, folder: current.folderID, hash: current.contentHash)
            ),
            "position": request.args["position"] ?? "end",
        ]
        if let folderUUID = read["folderIdentifier"] as? String, !folderUUID.isEmpty {
            result["folderIdentifier"] = folderUUID
        } else if !current.folderID.isEmpty {
            result["folderIdentifier"] = current.folderID
        }
        if request.args["preserveAttachments"] as? Bool == true {
            result["preserveAttachments"] = true
        }
        return shape(result, isWrite: false)
    }

    /// Refuses a rich append whose revisionBefore was issued for another note, or for this note in
    /// another folder. The hash half of the token is checked by `holdingRevisions`, which holds the
    /// write to the bridge revision taken after that check, as it holds an expectedContentHash.
    private static func appendRevisionCheck(
        _ request: Request,
        _ token: String,
        bridge: Bridge,
        runner: any NotesScriptRunning
    ) async throws {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The append lost the note's id.")
        }
        let revision: MoveRevision
        do {
            revision = try decodeMoveRevision(token, what: "append")
        } catch let error as MoveRevisionError {
            throw fail("invalid_revisionBefore", error.message)
        }
        let read = try await bridge(Request(action: "revision", args: ["id": id]))
        guard let scriptID = read["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the note.")
        }
        guard revision.note == scriptID else {
            throw fail("invalid_arguments", "revisionBefore was issued for a different note")
        }
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        guard revision.folder == current.folderID else {
            throw fail(
                "folder_changed",
                "the note is no longer in the folder it was in for the dry run; run the append with dryRun again"
            )
        }
    }

    /// A dry run of a one-note change (tags, checklist, table create, links, pin): writes nothing
    /// and returns the revisionBefore token for the real change, binding the note, the folder it
    /// is in, and a hash of its text, as the rich append's preview does. A pin token also binds
    /// the pinned state the bridge reads, so the real pin derives its expectedPinned from it.
    /// The other tokens also bind a digest of the builder's normalized change arguments, so an
    /// apply under changed arguments is refused as stale (a token minted before that binding
    /// existed carries no digest and still applies). A cross-note section-link token binds the
    /// target note's id, folder, and text hash too.
    /// Note-dependent targets are resolved before anything is minted, as the engine's previews
    /// refuse them up front: an after-match paragraph, a section heading or paragraph, a
    /// section link's target note and its folder, and a checklist set's item (see the
    /// `preview…` helpers below). `extra` echoes what the change will do, for the person
    /// approving it.
    private static func changePreview(
        _ request: Request,
        bridge: Bridge,
        runner: any NotesScriptRunning,
        extra: [String: Any] = [:],
        embedPinned: Bool = false
    ) async throws -> [String: Any] {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The preview lost the note's id.")
        }
        let read = try await bridge(Request(action: "revision", args: ["id": id]))
        guard let scriptID = read["id"] as? String, read["revision"] as? String != nil else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the note.")
        }
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        if current.isPasswordProtected {
            throw fail(
                "note_locked",
                "That note is password protected, so its contents cannot be read."
            )
        }
        if let folder = request.args["folderIdentifier"] as? String {
            let known = [current.folderID, read["folderIdentifier"] as? String, read["folderId"] as? String]
                .compactMap { $0 }
            guard known.contains(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) else {
                throw fail(
                    "folder_changed",
                    "The note is not in folder \(folder). Nothing was written."
                )
            }
        }
        // Resolve the note-dependent targets before minting anything, so a preview refuses
        // here what the writing call would refuse, without writing.
        var targetBinding: (note: String, folder: String, hash: String)?
        switch request.action {
        case "link.insert":
            try await previewLinkTarget(request, bridge: bridge, sourceScriptID: scriptID)
            try await previewAfterMatch(request, bridge: bridge)
        case "link.url":
            try await previewAfterMatch(request, bridge: bridge)
        case "link.section":
            targetBinding = try await previewSectionTarget(
                request,
                bridge: bridge,
                runner: runner,
                sourceScriptID: scriptID
            )
        case "checklist.set":
            try await previewChecklistSet(request, bridge: bridge)
        default:
            break
        }
        let pinnedNow: Bool? = {
            if let flag = read["pinned"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
                return flag.boolValue
            }
            return read["pinned"] as? Bool
        }()
        var revision = MoveRevision(note: scriptID, folder: current.folderID, hash: current.contentHash)
        if let targetBinding {
            revision.targetNote = targetBinding.note
            revision.targetFolder = targetBinding.folder
            revision.targetHash = targetBinding.hash
        }
        // A pin token binds the pinned state instead of the arguments: its builder derives
        // `expectedPinned` from the token at apply time, so the canonical arguments differ
        // between the preview and the apply by construction.
        let token =
            embedPinned
            ? encodePinRevision(revision, pinned: pinnedNow)
            : encodeMoveRevision(
                revision,
                extras: changeArgsDigest(request.args).map { ["args": $0] } ?? [:]
            )
        var result: [String: Any] = [
            "id": scriptID,
            "name": current.title,
            "title": current.title,
            "dryRun": true,
            "revisionBefore": token,
            "folderIdentifier": (read["folderIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? current.folderID,
        ]
        if embedPinned, let pinnedNow { result["currentlyPinned"] = pinnedNow }
        for (key, value) in extra { result[key] = value }
        return shape(result, isWrite: false)
    }

    /// A link insert's target note, resolved for the preview: it must exist (the bridge
    /// revision read refuses a missing or locked note) and must not be this note, as the
    /// writing call refuses both.
    private static func previewLinkTarget(
        _ request: Request,
        bridge: Bridge,
        sourceScriptID: String
    ) async throws {
        guard let target = request.args["target"] as? String else {
            throw fail("bridge_failed", "The link preview lost the target note's id.")
        }
        let read = try await bridge(Request(action: "revision", args: ["id": target]))
        guard let targetScriptID = read["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the target note.")
        }
        guard targetScriptID != sourceScriptID else {
            throw fail("invalid_target", "A note cannot link to itself.")
        }
    }

    /// The paragraph `afterMatch` names, resolved for the preview against the note's blocks,
    /// as `insertAfterMatchingParagraph` resolves it when the writing call runs: normalized
    /// (attachment glyphs gone, ends trimmed) whole-paragraph equality, refused when none or
    /// several match. A paragraph holding an inline attachment can also match by the text it
    /// displays (a chip's stored text or its target's title), which a block read does not
    /// carry, so when any block holds an object the bridge's own dry run arbitrates instead:
    /// it resolves through the same code the writing call uses and writes nothing.
    private static func previewAfterMatch(_ request: Request, bridge: Bridge) async throws {
        guard let match = request.args["afterMatch"] as? String else { return }
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The link preview lost the note's id.")
        }
        let structure = try await bridge(
            Request(action: "structure", args: ["id": id, "blocks": true, "paragraphs": false])
        )
        let blocks = structure["blocks"] as? [[String: Any]] ?? []
        let hasObjects = blocks.contains { block in
            guard let objects = block["objects"] as? [Any] else { return false }
            return !objects.isEmpty
        }
        if hasObjects {
            _ = try await bridge(Request(action: request.action, args: request.args))
            return
        }
        let wanted = normalizedParagraphTextForMatch(match)
        let matches = blocks.filter {
            normalizedParagraphTextForMatch($0["text"] as? String ?? "") == wanted
        }
        if matches.isEmpty {
            throw fail("paragraph_not_found", "No visible paragraph exactly matches afterMatch")
        }
        if matches.count > 1 {
            throw fail(
                "ambiguous_paragraph",
                "More than one visible paragraph exactly matches afterMatch"
            )
        }
    }

    /// A section link's target, resolved for the preview: the target note must exist, its
    /// folder guard must still hold (a target in another note, which needs one, or this note,
    /// which must not carry one), and the heading or paragraph it names must be there and
    /// unambiguous, as `actionLinkSection` checks before it writes. Returns the target's
    /// binding (scripting id, folder, text hash) for the token when the target is another
    /// note; nil for this note.
    private static func previewSectionTarget(
        _ request: Request,
        bridge: Bridge,
        runner: any NotesScriptRunning,
        sourceScriptID: String
    ) async throws -> (note: String, folder: String, hash: String)? {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The section-link preview lost the note's id.")
        }
        let targetIdent = (request.args["target"] as? String) ?? id
        let read = try await bridge(Request(action: "revision", args: ["id": targetIdent]))
        guard let targetScriptID = read["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the target note.")
        }
        let targetFolder = request.args["targetFolderIdentifier"] as? String
        let sameNote = targetScriptID == sourceScriptID
        if sameNote {
            if targetFolder != nil {
                throw fail(
                    "invalid_target",
                    "targetFolderIdentifier goes with a target in another note."
                )
            }
        } else {
            guard let targetFolder else {
                throw fail(
                    "invalid_target_folder",
                    "A section link into another note needs targetFolderIdentifier."
                )
            }
            let known = [read["folderIdentifier"] as? String, read["folderId"] as? String]
                .compactMap { $0 }
            guard known.contains(where: { $0.caseInsensitiveCompare(targetFolder) == .orderedSame })
            else {
                throw fail(
                    "folder_changed",
                    "The note is not in folder \(targetFolder). Nothing was written."
                )
            }
        }
        try await previewSectionParagraph(request, targetIdent: targetIdent, bridge: bridge)
        guard !sameNote else { return nil }
        let current = try await NotesOrganizeTools.fetchNote(targetScriptID, runner: runner)
        if current.isPasswordProtected {
            throw fail(
                "note_locked",
                "That note is password protected, so its contents cannot be read."
            )
        }
        return (targetScriptID, current.folderID, current.contentHash)
    }

    /// The paragraph a section link names, resolved for the preview against the target's
    /// blocks or paragraph list, mirroring `findSectionParagraph`: a paragraph ID names any
    /// paragraph carrying it; a heading names the one heading or subheading equal to it
    /// (ignoring case), else the one containing it, and several candidates refuse; with
    /// neither, the first heading or subheading.
    private static func previewSectionParagraph(
        _ request: Request,
        targetIdent: String,
        bridge: Bridge
    ) async throws {
        if let paragraphID = request.args["paragraphId"] as? String {
            let listing = try await bridge(
                Request(action: "paragraph.list", args: ["id": targetIdent])
            )
            let paragraphs = listing["paragraphs"] as? [[String: Any]] ?? []
            let found = paragraphs.contains { paragraph in
                if let ident = paragraph["identifier"] as? String,
                    ident.caseInsensitiveCompare(paragraphID) == .orderedSame
                {
                    return true
                }
                let identifiers = (paragraph["identifiers"] as? [Any] ?? [])
                    .compactMap { $0 as? String }
                return identifiers.contains {
                    $0.caseInsensitiveCompare(paragraphID) == .orderedSame
                }
            }
            guard found else {
                throw fail(
                    "invalid_request",
                    "no paragraph with id \(paragraphID) in target note"
                )
            }
            return
        }
        let structure = try await bridge(
            Request(action: "structure", args: ["id": targetIdent, "blocks": true, "paragraphs": false])
        )
        let blocks = structure["blocks"] as? [[String: Any]] ?? []
        guard blocks.contains(where: { !normalizedParagraphTextForMatch($0["text"] as? String ?? "").isEmpty }) else {
            throw fail("invalid_request", "target note has no text to link to")
        }
        let headings = blocks.filter { block in
            let styleType = (block["styleType"] as? NSNumber)?.intValue
            let style = block["style"] as? String
            let isHeading = styleType == 1 || styleType == 2 || style == "heading" || style == "subheading"
            return isHeading && !normalizedParagraphTextForMatch(block["text"] as? String ?? "").isEmpty
        }
        if let heading = request.args["heading"] as? String {
            let wanted = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let texts = headings.map {
                normalizedParagraphTextForMatch($0["text"] as? String ?? "").lowercased()
            }
            let exact = texts.filter { $0 == wanted }
            let containing = texts.filter { $0 != wanted && $0.range(of: wanted) != nil }
            let matches = exact.isEmpty ? containing : exact
            if matches.count > 1 {
                throw fail(
                    "ambiguous_paragraph",
                    "heading '\(heading)' matches \(matches.count) headings; "
                        + "use the exact heading text or a paragraph ID"
                )
            }
            guard !matches.isEmpty else {
                throw fail("invalid_request", "heading '\(heading)' not found in target note")
            }
            return
        }
        guard !headings.isEmpty else {
            throw fail("invalid_request", "no heading found in target note")
        }
    }

    /// The checklist item a set names, resolved for the preview against the note's checklist
    /// as `actionChecklistSet` resolves it when the writing call runs: an index within the
    /// item count, or the one item whose text equals the given text ignoring case. Refused
    /// up front when the item is missing or the text is ambiguous.
    private static func previewChecklistSet(_ request: Request, bridge: Bridge) async throws {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The checklist preview lost the note's id.")
        }
        let listing = try await bridge(Request(action: "checklist.get", args: ["id": id]))
        let items = listing["items"] as? [[String: Any]] ?? []
        if let index = request.args["index"] as? Int {
            guard index < items.count else {
                throw fail(
                    "invalid_index",
                    "The note has \(items.count) checklist items; index is zero based."
                )
            }
            return
        }
        if let text = request.args["text"] as? String {
            let hits = items.filter {
                (($0["text"] as? String) ?? "").lowercased() == text.lowercased()
            }
            if hits.isEmpty {
                throw fail("item_not_found", "No checklist item has that text.")
            }
            if hits.count > 1 {
                throw fail(
                    "item_ambiguous",
                    "More than one checklist item has that text. Use index."
                )
            }
        }
    }

    /// What a dry run echoes of the change it previews, by bridge action.
    private static func previewExtras(for request: Request) -> [String: Any] {
        let args = request.args
        switch request.action {
        case "tags.change":
            var extra: [String: Any] = ["mode": args["mode"] ?? ""]
            if let tags = args["tags"] { extra["tags"] = tags }
            return extra
        case "checklist.add":
            var extra: [String: Any] = [
                "items": args["items"] ?? [], "done": args["done"] ?? false,
                "replace": args["replace"] ?? false,
            ]
            if extra["replace"] as? Bool != true { extra["replace"] = false }
            return extra
        case "checklist.set":
            var extra: [String: Any] = ["done": args["done"] ?? false]
            if let index = args["index"] { extra["index"] = index }
            if let text = args["text"] { extra["text"] = text }
            return extra
        case "table.create":
            let rows = args["rows"] as? [[String]] ?? []
            return ["rowCount": rows.count, "columnCount": rows.first?.count ?? 0]
        case "link.insert":
            var extra: [String: Any] = ["target": args["target"] ?? "", "placement": "end"]
            if let label = args["label"] { extra["label"] = label }
            if let afterMatch = args["afterMatch"] as? String {
                extra["placement"] = "afterMatch"
                extra["afterMatch"] = afterMatch
            }
            return extra
        case "link.url":
            var extra: [String: Any] = ["url": args["url"] ?? "", "card": args["card"] ?? true, "placement": "end"]
            if let afterMatch = args["afterMatch"] as? String {
                extra["placement"] = "afterMatch"
                extra["afterMatch"] = afterMatch
            }
            return extra
        case "link.section":
            var extra: [String: Any] = [
                "target": args["target"] ?? args["id"] ?? "",
                "position": args["position"] ?? "end",
                "clearExistingSectionLinks": args["clearExistingSectionLinks"] ?? false,
            ]
            if let heading = args["heading"] { extra["heading"] = heading }
            if let paragraphID = args["paragraphId"] { extra["paragraphId"] = paragraphID }
            return extra
        case "pin":
            return ["pinned": args["pinned"] ?? false]
        default:
            return [:]
        }
    }

    /// Refuses a change whose revisionBefore was issued for another note, or for this note in
    /// another folder. The hash half of the token is checked by `holdingRevisions`, which holds
    /// the write to the bridge revision taken after that check, as it holds an expectedContentHash.
    /// A token that bound the change's arguments (every guarded kind but pin, whose binding is
    /// its pinned state) also refuses a change whose normalized arguments differ from the
    /// preview's, and a cross-note section-link token refuses a target note that is no longer
    /// the preview's target, in its folder, or with its text. Tokens minted before those
    /// bindings existed carry neither and are held only to the note, folder, and hash.
    private static func verifyChangeRevision(
        _ request: Request,
        token: String,
        what: String,
        bridge: Bridge,
        runner: any NotesScriptRunning
    ) async throws {
        guard let id = request.args["id"] as? String else {
            throw fail("bridge_failed", "The change lost the note's id.")
        }
        let revision: MoveRevision
        do {
            revision = try decodeMoveRevision(token, what: what)
        } catch let error as MoveRevisionError {
            throw fail("invalid_revisionBefore", error.message)
        }
        let read = try await bridge(Request(action: "revision", args: ["id": id]))
        guard let scriptID = read["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no revision of the note.")
        }
        guard revision.note == scriptID else {
            throw fail("invalid_arguments", "revisionBefore was issued for a different note")
        }
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        guard revision.folder == current.folderID else {
            throw fail(
                "folder_changed",
                "the note is no longer in the folder it was in for the dry run; run the \(what) with dryRun again"
            )
        }
        if let bound = tokenArgsDigest(token), bound != changeArgsDigest(request.args) {
            throw fail(
                "stale",
                "The change arguments differ from the dry run that issued revisionBefore. "
                    + "Nothing was changed. Run the \(what) with dryRun again."
            )
        }
        if let targetNote = revision.targetNote {
            let targetIdent = (request.args["target"] as? String) ?? id
            let targetRead = try await bridge(Request(action: "revision", args: ["id": targetIdent]))
            guard let targetScriptID = targetRead["id"] as? String else {
                throw fail(
                    "bridge_failed",
                    "The NotesShared bridge gave no revision of the target note."
                )
            }
            guard targetScriptID == targetNote else {
                throw fail(
                    "stale",
                    "The target note is not the one the dry run named. Nothing was changed. Run the \(what) with dryRun again."
                )
            }
            let targetCurrent = try await NotesOrganizeTools.fetchNote(targetScriptID, runner: runner)
            if let targetFolder = revision.targetFolder, targetCurrent.folderID != targetFolder {
                throw fail(
                    "folder_changed",
                    "the target note is no longer in the folder it was in for the dry run; run the \(what) with dryRun again"
                )
            }
            if let targetHash = revision.targetHash, targetCurrent.contentHash != targetHash {
                throw fail(
                    "stale",
                    "The target note changed since the dry run that issued revisionBefore. "
                        + "Nothing was changed. Run the \(what) with dryRun again."
                )
            }
        }
    }

    /// The dry-run word for a bridge action's token, as its builder names it.
    private static func revisionWhat(for action: String) -> String? {
        switch action {
        case "tags.change": return "tag change"
        case "checklist.add", "checklist.set": return "checklist change"
        case "table.create": return "table create"
        case "link.insert", "link.url": return "link change"
        case "link.section": return "section link"
        case "pin": return "pin"
        default: return nil
        }
    }

    /// Validates a tool call, runs it, and shapes the result. The settings are checked first.
    static func run(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults = .standard,
        bridge: Bridge = NotesPrivate.perform,
        runner: any NotesScriptRunning = AppleNotesScriptRunner(),
        editor: any NotesEditing = NotesEditingUnavailable(),
        cards: any NotesLinkCardFetching = LiveNotesLinkCardFetcher(),
        attachmentGuard: NotesAttachmentGuard = .unreadable,
        syncNudgeEnvironment: NotesUploadNudge.Environment = .live,
        syncPushEnvironment: NotesSyncPush.Environment = .live
    ) async throws -> [String: Any] {
        guard isEnabled(defaults: defaults) else { throw fail("private_disabled", disabledMessage) }
        if tool == NotesRecover.toolName {
            return try await NotesRecover.run(
                arguments: arguments,
                defaults: defaults,
                bridge: bridge,
                runner: runner,
                attachmentGuard: attachmentGuard
            )
        }
        if tool == NotesEdit.toolName {
            return try await NotesEdit.run(
                arguments: arguments,
                defaults: defaults,
                bridge: bridge,
                runner: runner,
                editor: editor,
                attachmentGuard: attachmentGuard
            )
        }
        // The sync tools change Notes or the Notes app (a touch is a save made by Notes; a push quits it),
        // so both sit behind "Allow tools that make changes" like every other change, and neither goes
        // through the bridge as a single request: the nudge loops over bridge reads and scripting touches,
        // and the push drives the app itself.
        if tool == "notes_sync_nudge" {
            var options = try syncNudgeOptions(arguments)
            guard NotesWriteTools.writesEnabled(in: defaults) else {
                throw fail("writes_disabled", writesDisabledMessage)
            }
            var timeoutWarning: String?
            if isPhoneCaller, options.timeout > phoneSyncNudgeTimeoutCap {
                options.timeout = phoneSyncNudgeTimeoutCap
                timeoutWarning =
                    "The timeout was shortened to \(Int(phoneSyncNudgeTimeoutCap.components.seconds)) seconds because this call came from an iPhone, whose call budget is shorter than the requested timeout."
            }
            let outcome = try await NotesUploadNudge.syncNudge(options, environment: syncNudgeEnvironment)
            var nudgeResult = shape(
                [
                    "status": outcome.status,
                    "touched": outcome.touchedIDs,
                    "pending": outcome.pendingIDs,
                    "touchRounds": outcome.touchRounds,
                    "verified": outcome.verified,
                    "timeout": Int(options.timeout.components.seconds),
                    "wait": Int(options.wait.components.seconds),
                ],
                isWrite: true
            )
            if let timeoutWarning { nudgeResult["warnings"] = [timeoutWarning] }
            return nudgeResult
        }
        if tool == "notes_sync_push" {
            var parsed = try syncPushArguments(arguments)
            guard NotesWriteTools.writesEnabled(in: defaults) else {
                throw fail("writes_disabled", writesDisabledMessage)
            }
            var timeoutWarning: String?
            if isPhoneCaller, parsed.timeout > phoneSyncPushTimeoutCap {
                parsed.timeout = phoneSyncPushTimeoutCap
                timeoutWarning =
                    "The timeout was shortened to \(Int(phoneSyncPushTimeoutCap.components.seconds)) seconds per wait because this call came from an iPhone, whose call budget is shorter than the requested timeout."
            }
            var result = try await NotesSyncPush.run(
                timeout: parsed.timeout,
                verifyFolders: parsed.verifyFolders,
                account: parsed.account,
                environment: syncPushEnvironment
            )
            result["timeout"] = Int(parsed.timeout.components.seconds)
            if let timeoutWarning {
                var warnings = result["warnings"] as? [String] ?? []
                warnings.append(timeoutWarning)
                result["warnings"] = warnings
            }
            return shape(result, isWrite: true)
        }
        var request = try request(tool: tool, arguments: arguments)
        if request.action == "table.edit" {
            return try await NotesEdit.run(
                arguments: request.args,
                defaults: defaults,
                bridge: bridge,
                runner: runner,
                editor: editor,
                attachmentGuard: attachmentGuard
            )
        }
        let write = isWrite(tool: tool, arguments: arguments)
        if write, !NotesWriteTools.writesEnabled(in: defaults) {
            throw fail("writes_disabled", writesDisabledMessage)
        }
        if tool == "notes_append_rich" {
            if request.args["dryRun"] as? Bool == true {
                return try await appendPreview(request, bridge: bridge, runner: runner)
            }
            let revisionText =
                (arguments["revisionBefore"] as? String) ?? (arguments["revision_before"] as? String)
            if let revisionText {
                try await appendRevisionCheck(request, revisionText, bridge: bridge, runner: runner)
            }
        }
        if let what = revisionWhat(for: request.action) {
            if request.args["dryRun"] as? Bool == true {
                return try await changePreview(
                    request,
                    bridge: bridge,
                    runner: runner,
                    extra: previewExtras(for: request),
                    embedPinned: request.action == "pin"
                )
            }
            let revisionText =
                (arguments["revisionBefore"] as? String) ?? (arguments["revision_before"] as? String)
            if let revisionText {
                try await verifyChangeRevision(request, token: revisionText, what: what, bridge: bridge, runner: runner)
            }
        }
        var cardNote: String?
        if request.action == "link.url", request.args["card"] as? Bool == true {
            (request, cardNote) = await NotesLinkCards.withPreview(request, fetcher: cards)
        }
        var result = try await bridge(try await holdingRevisions(request, bridge: bridge, runner: runner))
        if let cardNote { result["cardNote"] = cardNote }
        if tool == "notes_structure" { result["cloudSync"] = cloudSync(from: result["cloudSync"]) }
        if tool == "notes_list_drawings" { result = drawingsWithSVG(result) }
        return shape(result, isWrite: write)
    }
}

// MARK: - Link cards

/// The preview that makes a link a card in Notes: what Notes shows (title, summary, picture) and the
/// archived `LPLinkMetadata` it keeps with the attachment.
enum NotesLinkCards {
    static let maxURLLength = 2000

    /// How long the fetch waits for the page.
    static let timeout: TimeInterval = 10

    struct Preview: Sendable, Equatable {
        var title: String?
        var summary: String?
        /// The archived `LPLinkMetadata`.
        var metadata: Data
        /// The card's picture as PNG, and its size in pixels.
        var image: Data?
        var imageWidth: Int = 0
        var imageHeight: Int = 0
    }

    /// An http or https address with a host, or nil.
    static func validatedURL(_ text: String) -> URL? {
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty, let url = parts.url
        else { return nil }
        return url
    }

    /// The bridge's arguments with the preview's fields added.
    static func args(_ args: [String: Any], adding preview: Preview) -> [String: Any] {
        var out = args
        out["cardMetadata"] = preview.metadata.base64EncodedString()
        if let title = preview.title { out["cardTitle"] = title }
        if let summary = preview.summary { out["cardSummary"] = summary }
        if let image = preview.image, preview.imageWidth > 0, preview.imageHeight > 0 {
            out["cardImage"] = image.base64EncodedString()
            out["cardImageWidth"] = preview.imageWidth
            out["cardImageHeight"] = preview.imageHeight
        }
        return out
    }

    static let fallbackNote =
        "iMCP+ could not get a preview of the page in time, so the address was added as a line of text that is a tappable link, not a card."

    /// A request for a link card with the page's preview added. When the preview can't be had, the request
    /// asks for a plain link instead, and a note says why.
    static func withPreview(
        _ request: NotesPrivate.Request,
        fetcher: any NotesLinkCardFetching
    ) async -> (NotesPrivate.Request, String?) {
        var args = request.args
        guard let text = args["url"] as? String, let url = validatedURL(text),
            let preview = await fetcher.preview(for: url)
        else {
            args["card"] = false
            return (
                NotesPrivate.Request(action: request.action, args: args, expectedHashes: request.expectedHashes),
                fallbackNote
            )
        }
        return (
            NotesPrivate.Request(
                action: request.action,
                args: Self.args(args, adding: preview),
                expectedHashes: request.expectedHashes
            ), nil
        )
    }
}

/// Gets the preview of a page.
protocol NotesLinkCardFetching: Sendable {
    /// The page's preview, or nil when it can't be had in `NotesLinkCards.timeout` seconds.
    func preview(for url: URL) async -> NotesLinkCards.Preview?
}

/// Fetches the preview with LinkPresentation, the way Notes does for a pasted link.
struct LiveNotesLinkCardFetcher: NotesLinkCardFetching {
    func preview(for url: URL) async -> NotesLinkCards.Preview? {
        await withTaskGroup(of: NotesLinkCards.Preview?.self) { group in
            group.addTask { await Self.fetch(url) }
            // LinkPresentation stops at its own timeout; this covers loading the pictures too.
            group.addTask {
                try? await Task.sleep(for: .seconds(NotesLinkCards.timeout + 8))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    @MainActor
    private static func fetch(_ url: URL) async -> NotesLinkCards.Preview? {
        let provider = LPMetadataProvider()
        provider.timeout = NotesLinkCards.timeout
        guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return nil }
        // The archive holds the pictures only once they are loaded.
        let image = await load(metadata.imageProvider)
        _ = await load(metadata.iconProvider)
        guard
            let archived = try? NSKeyedArchiver.archivedData(withRootObject: metadata, requiringSecureCoding: true)
        else { return nil }
        var preview = NotesLinkCards.Preview(title: metadata.title, summary: nil, metadata: archived)
        if let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        {
            preview.image = png
            preview.imageWidth = rep.pixelsWide
            preview.imageHeight = rep.pixelsHigh
        }
        return preview
    }

    @MainActor
    private static func load(_ provider: NSItemProvider?) async -> NSImage? {
        guard let provider, provider.canLoadObject(ofClass: NSImage.self) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSImage.self) { object, _ in
                continuation.resume(returning: object as? NSImage)
            }
        }
    }
}
