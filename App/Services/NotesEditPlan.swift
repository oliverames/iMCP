import CryptoKit
import Foundation
import TopoText

/// The sync identity (replica UUID) that iMCP's edits are attributed to, one per install.
///
/// Notes picks a replica for a local edit in `-[ICCloudSyncingObject currentReplicaID]`. It looks the
/// replica up by the running app's bundle identifier in the account's stored table, which holds only
/// the Notes app's own identifiers. iMCP is not in that table, so Notes falls back to a new random
/// UUID for every note object, and each one adds a replica to that note's vector timestamp for good.
/// iMCP keeps one UUID of its own instead and hands it to the bridge on every edit.
enum NotesReplicaIdentity {
    static let defaultsKey = "notesEditReplicaID"

    /// The stored identity, created on first use. Never Notes.app's replica: two writers on one replica
    /// can give one clock value to two characters.
    static func current(in defaults: UserDefaults) -> UUID {
        if let stored = defaults.string(forKey: defaultsKey), let id = UUID(uuidString: stored) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: defaultsKey)
        return id
    }
}

/// The pure half of `notes_edit`, which changes a note's text in place while keeping its links,
/// checklists, tables, tags, and attachments.
///
/// TopoText plans and validates the edit: it applies the model's edits to the note's stored document
/// and refuses what it can't do safely. iMCP never stores TopoText's bytes. It decodes them with
/// Notes' own mergeable string (in the bridge), turns the difference from the note's current text into
/// range edits (`NotesEdit.plan`), and Notes' own `replaceCharactersInRange:withAttributedString:`
/// applies those, so Notes writes its own merge state, title, snippet and sync marks.
///
/// This file reaches NotesShared only through the bridge actions `edit_snapshot`, `edit_decode` and
/// `edit_apply`, so everything here is unit tested without Apple's private framework.
enum NotesEdit {
    static let toolName = "notes_edit"
    static let maxEdits = 200
    static let maxParagraphs = 100
    static let maxFindLength = 2_000
    static let previewTextLimit = 4_000
    static let previewParagraphLimit = 500
    static let previewParagraphTextLimit = 200

    // MARK: - Reading the arguments

    /// A call to `notes_edit`, once checked.
    struct Parsed {
        var id: String
        var expectedHash: String
        var dryRun: Bool
        /// The text edits, in order.
        var edits: [NoteEdit]
        /// For an `insert_paragraphs` edit (by its index in `edits`), the style of each of its paragraphs that
        /// TopoText has no name for (heading, subheading, monospaced, dashed). Such an edit is planned natively.
        var paragraphStyles: [Int: [ParagraphSpec]] = [:]
        /// Whether an edit carries U+FFFC, which stands for an attachment that stays where it is. TopoText refuses that
        /// text, so such a call is planned natively.
        var carriesAttachmentMarks = false
        /// The `delete_range` edits (by index in `edits`) that keep the paragraphs holding an attachment and delete the rest.
        var keepingAttachments: Set<Int> = []
        /// The style and run changes (`set_style`, `format_text`), applied after the text edits, to the note they leave.
        var formats: [Format] = []
        /// Whether web and mail addresses in the text that the edit adds become links. On unless the call turns it off.
        var linkify = true
        /// A change to a table cell or an attachment, which goes alone in its call (`ObjectEdit`).
        var objectEdit: ObjectEdit?
    }

    struct ParagraphSpec: Equatable {
        var style: String
        var checked: Bool
    }

    /// The styles that `set_style` and new paragraphs take, with the names Notes' own styles are read back by.
    static let paragraphStyleNames: [String] = [
        "title", "heading", "subheading", "body", "monospaced", "bulleted", "dashed", "numbered", "checklist",
    ]

    /// The styles a new paragraph can have. Title only where the paragraph lands first in the note (the planner checks).
    static let newParagraphStyleNames: [String] = paragraphStyleNames

    /// A change to a paragraph's style or to the formatting of its text, keeping the text itself.
    ///
    /// `set_style` sets `style` (and with `clearBold` removes bold from the paragraph). `format_text` sets or clears
    /// bold, italic, underline, strikethrough and a link on the paragraph's text or on one match in it. `checked` is
    /// the native planner's `set_checked`.
    struct Format: Equatable {
        var paragraph: NoteEdit.ParagraphAnchor
        var style: String?
        var clearBold = false
        /// For `format_text`: the text in the paragraph to change, or the whole paragraph's text when nil.
        var find: String?
        var occurrence: Int?
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var strikethrough: Bool?
        /// For `format_text`: a web or mail address to link the text to, or the removal of its links.
        var link: LinkChange?
        var checked: Bool?
    }

    /// What `format_text`'s `link` does: puts a link on the text (Notes' link attribute, as linkify sets it), or takes
    /// every link off it.
    enum LinkChange: Equatable {
        case set(String)
        case remove

        /// The value the bridge takes: the address, or null to remove.
        var bridgeValue: Any {
            switch self {
            case .set(let url): return url
            case .remove: return NSNull()
            }
        }
    }

    /// The schemes `format_text` links to. A link to another note is an inline object in Notes, not a link on text,
    /// so notes:// and applenotes: are refused with a pointer to notes_link.
    static let linkSchemes: Set<String> = ["http", "https", "mailto"]
    static let maxLinkLength = 2_000

    /// `raw` as the address Notes stores for a link (`NSURL`'s absolute string), or a refusal that says why not.
    static func linkTarget(_ raw: String) throws -> String {
        let given = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty, given.utf16.count <= maxLinkLength else {
            throw fail(
                "invalid_link",
                "link must be an address of 1 to \(maxLinkLength) characters, or null to remove links."
            )
        }
        let clean = given.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.value >= 0x20 && $0.value != 0x7F
        }
        guard clean else {
            throw fail("invalid_link", "link must not contain spaces or control characters. Percent-encode them.")
        }
        guard let url = URL(string: given), let scheme = url.scheme?.lowercased() else {
            throw fail("invalid_link", "link must be a full address that starts with http://, https:// or mailto:.")
        }
        if scheme == "notes" || scheme == "applenotes" {
            throw fail(
                "invalid_link",
                "A link to another note is an inline object in Notes, not a link on text. Use notes_link to add one."
            )
        }
        guard linkSchemes.contains(scheme) else {
            throw fail(
                "invalid_link",
                "link must start with http://, https:// or mailto:. Other kinds of address are refused."
            )
        }
        if scheme == "mailto" {
            let address = given.dropFirst("mailto:".count)
            guard address.contains("@"), !address.hasPrefix("@") else {
                throw fail("invalid_link", "A mailto: link needs an address, such as mailto:name@example.com.")
            }
        } else if (url.host ?? "").isEmpty {
            throw fail("invalid_link", "An http or https link needs a host, such as https://example.com.")
        }
        return url.absoluteString
    }

    private static func fail(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    static let allowedProperties: Set<String> = ["id", "expectedContentHash", "dryRun", "edits", "linkify"]
    static let formatOps: Set<String> = ["set_style", "format_text"]
    /// The edits to tables and attachments. Each goes alone in its call and is made by the bridge's `edit_object`.
    static let objectOps: Set<String> = [
        "set_cell", "insert_rows", "delete_attachment", "move_attachment", "insert_attachment",
    ]

    /// The properties that each `op` takes, besides `op`.
    static let opProperties: [String: Set<String>] = [
        "replace_text": ["find", "in_paragraph", "occurrence", "range", "with"],
        "delete_text": ["find", "in_paragraph", "occurrence", "range"],
        "insert_text": ["text", "before", "after", "start_of_paragraph", "end_of_paragraph", "offset"],
        "replace_paragraph": ["paragraph", "with"],
        "delete_paragraph": ["paragraph", "through"],
        "delete_range": ["from", "to", "keep_attachments"],
        "insert_paragraphs": ["paragraphs", "position"],
        "set_checked": ["paragraph", "checked"],
        "set_style": ["paragraph", "style", "clear_bold"],
        "format_text": ["paragraph", "find", "occurrence", "bold", "italic", "underline", "strikethrough", "link"],
        "set_cell": ["table", "attachment", "row", "column", "text"],
        "insert_rows": ["table", "attachment", "rows", "at"],
        "delete_attachment": ["attachment"],
        "move_attachment": ["attachment", "paragraph", "place"],
        "insert_attachment": ["path", "base64", "filename", "paragraph", "place"],
    ]

    static func parse(_ args: [String: Any]) throws -> Parsed {
        try NotesPrivate.reject(args, allowed: allowedProperties)
        let id = try NotesPrivate.noteIdentifier(try NotesPrivate.string(args, "id", required: true, limit: 600)!)
        guard let hash = try NotesPrivate.string(args, "expectedContentHash", required: false, limit: 128) else {
            throw fail(
                "missing_expectedContentHash",
                "expectedContentHash is required: read the note with notes_get and pass its contentHash."
            )
        }
        let dryRun = try NotesPrivate.bool(args, "dryRun") ?? false
        let linkify = try NotesPrivate.bool(args, "linkify") ?? true
        guard let raw = args["edits"] as? [Any], !raw.isEmpty else {
            throw fail("invalid_edits", "edits must be a non-empty array of edit objects.")
        }
        guard raw.count <= maxEdits else { throw fail("invalid_edits", "At most \(maxEdits) edits per call.") }
        var budget = Budget(remaining: NotesPrivate.maxContentLength)
        var parsed = Parsed(id: id, expectedHash: hash, dryRun: dryRun, edits: [], linkify: linkify)
        for (index, item) in raw.enumerated() {
            guard let object = item as? [String: Any] else {
                throw fail("invalid_edits", "Edit \(index) must be an object with an op.")
            }
            do {
                if let op = object["op"] as? String, objectOps.contains(op) {
                    guard raw.count == 1 else {
                        throw fail(
                            "invalid_edits",
                            "set_cell, insert_rows, delete_attachment, move_attachment and insert_attachment go alone, one edit per call."
                        )
                    }
                    parsed.objectEdit = try objectEdit(object, op: op, budget: &budget)
                    continue
                }
                if let op = object["op"] as? String, formatOps.contains(op) {
                    parsed.formats.append(try format(object, op: op, budget: &budget))
                    continue
                }
                parsed.edits.append(try edit(object, budget: &budget))
                if object["op"] as? String == "delete_range", try NotesPrivate.bool(object, "keep_attachments") == true
                {
                    parsed.keepingAttachments.insert(parsed.edits.count - 1)
                }
                if let specs = try newParagraphSpecs(object),
                    specs.contains(where: { !topoTextStyles.contains($0.style) })
                {
                    parsed.paragraphStyles[parsed.edits.count - 1] = specs
                }
                if ["with", "text"].contains(where: { (object[$0] as? String)?.contains("\u{FFFC}") == true }) {
                    parsed.carriesAttachmentMarks = true
                }
            } catch let error as NotesPrivate.Failure { throw fail(error.code, "Edit \(index): \(error.message)") }
        }
        return parsed
    }

    private static let topoTextStyles: Set<String> = ["body", "bulleted", "numbered", "checklist"]

    /// The styles that an `insert_paragraphs` edit gives its paragraphs, one for each, or nil for other ops.
    private static func newParagraphSpecs(_ object: [String: Any]) throws -> [ParagraphSpec]? {
        guard object["op"] as? String == "insert_paragraphs", let raw = object["paragraphs"] as? [Any] else {
            return nil
        }
        return raw.map { item in
            let value = item as? [String: Any] ?? [:]
            return ParagraphSpec(
                style: value["style"] as? String ?? "body",
                checked: value["checked"] as? Bool ?? false
            )
        }
    }

    /// The characters that a call may carry in all, so a call stays within what a note can hold.
    private struct Budget {
        var remaining: Int
        mutating func spend(_ text: String) throws {
            remaining -= text.utf16.count
            if remaining < 0 {
                throw fail(
                    "invalid_edits",
                    "The edits carry more than \(NotesPrivate.maxContentLength) characters in all."
                )
            }
        }
    }

    private static func format(_ object: [String: Any], op: String, budget: inout Budget) throws -> Format {
        try NotesPrivate.reject(object, allowed: (opProperties[op] ?? []).union(["op"]))
        let paragraph = try anchor(object, "paragraph", &budget)
        if op == "set_style" {
            guard let name = object["style"] as? String, paragraphStyleNames.contains(name) else {
                throw fail("invalid_style", "style must be one of: \(paragraphStyleNames.joined(separator: ", ")).")
            }
            return Format(
                paragraph: paragraph,
                style: name,
                clearBold: try NotesPrivate.bool(object, "clear_bold") ?? false
            )
        }
        var out = Format(paragraph: paragraph)
        if object["find"] != nil {
            out.find = try text(object, "find", &budget, limit: maxFindLength)
        } else if object["occurrence"] != nil {
            throw fail("invalid_arguments", "occurrence goes with find.")
        }
        out.occurrence = object["occurrence"] == nil ? nil : try integer(object, "occurrence", minimum: 1)
        out.bold = try NotesPrivate.bool(object, "bold")
        out.italic = try NotesPrivate.bool(object, "italic")
        out.underline = try NotesPrivate.bool(object, "underline")
        out.strikethrough = try NotesPrivate.bool(object, "strikethrough")
        if let raw = object["link"] {
            if raw is NSNull {
                out.link = .remove
            } else if let given = raw as? String {
                let url = try linkTarget(given)
                try budget.spend(url)
                out.link = .set(url)
            } else {
                throw fail("invalid_link", "link must be an address (a string), or null to remove links.")
            }
        }
        let runChange = [out.bold, out.italic, out.underline, out.strikethrough].contains { $0 != nil }
        guard runChange || out.link != nil else {
            throw fail(
                "invalid_arguments",
                "format_text needs at least one of bold, italic, underline, strikethrough (true to set it, false to clear it), or link (an address, or null to remove links)."
            )
        }
        return out
    }

    private static func edit(_ object: [String: Any], budget: inout Budget) throws -> NoteEdit {
        guard let op = object["op"] as? String, let allowed = opProperties[op] else {
            throw fail("invalid_op", "op must be one of: \(opProperties.keys.sorted().joined(separator: ", ")).")
        }
        try NotesPrivate.reject(object, allowed: allowed.union(["op"]))
        switch op {
        case "replace_text":
            return .replaceText(
                try selection(object, budget: &budget),
                with: try text(object, "with", &budget, empty: true)
            )
        case "delete_text":
            return .deleteText(try selection(object, budget: &budget))
        case "insert_text":
            let new = try text(object, "text", &budget)
            let places = ["before", "after", "start_of_paragraph", "end_of_paragraph", "offset"].filter {
                object[$0] != nil && !(object[$0] is NSNull)
            }
            guard places.count == 1 else {
                throw fail(
                    "invalid_arguments",
                    "insert_text takes exactly one of before, after, start_of_paragraph, end_of_paragraph, offset."
                )
            }
            switch places[0] {
            case "before": return .insertText(new, at: .before(try match(try nested(object, "before"), &budget)))
            case "after": return .insertText(new, at: .after(try match(try nested(object, "after"), &budget)))
            case "start_of_paragraph":
                return .insertText(new, at: .startOfParagraph(try anchor(object, "start_of_paragraph", &budget)))
            case "end_of_paragraph":
                return .insertText(new, at: .endOfParagraph(try anchor(object, "end_of_paragraph", &budget)))
            default: return .insertText(new, at: .offset(try integer(object, "offset", minimum: 0)))
            }
        case "replace_paragraph":
            return .replaceText(
                .paragraphText(try anchor(object, "paragraph", &budget)),
                with: try text(object, "with", &budget, empty: true)
            )
        case "delete_paragraph":
            let through = object["through"] == nil ? nil : try anchor(object, "through", &budget)
            return .deleteParagraphs(try anchor(object, "paragraph", &budget), through: through)
        case "delete_range":
            return .deleteParagraphs(try anchor(object, "from", &budget), through: try anchor(object, "to", &budget))
        case "insert_paragraphs":
            return .insertParagraphs(try newParagraphs(object, &budget), at: try position(object, &budget))
        default:
            guard let checked = try NotesPrivate.bool(object, "checked") else {
                throw fail("missing_checked", "set_checked needs checked (true or false).")
            }
            return .setChecked(checked, at: try anchor(object, "paragraph", &budget))
        }
    }

    private static func text(
        _ object: [String: Any],
        _ key: String,
        _ budget: inout Budget,
        empty: Bool = false,
        limit: Int = NotesPrivate.maxContentLength
    ) throws -> String {
        guard let raw = object[key], !(raw is NSNull) else { throw fail("missing_\(key)", "\(key) is required.") }
        guard let value = raw as? String else { throw fail("invalid_\(key)", "\(key) must be a string.") }
        if value.isEmpty, !empty { throw fail("invalid_\(key)", "\(key) must not be empty.") }
        guard value.utf16.count <= limit else {
            throw fail("invalid_\(key)", "\(key) can be at most \(limit) characters.")
        }
        try budget.spend(value)
        return value
    }

    private static func integer(_ object: [String: Any], _ key: String, minimum: Int) throws -> Int {
        guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let value = Int(exactly: number), value >= minimum, value < 10_000_000
        else {
            throw fail("invalid_\(key)", "\(key) must be a whole number, \(minimum) or more.")
        }
        return value
    }

    private static func nested(_ object: [String: Any], _ key: String) throws -> [String: Any] {
        guard let value = object[key] as? [String: Any] else {
            throw fail("invalid_\(key)", "\(key) must be an object.")
        }
        return value
    }

    /// A paragraph named by `{"index": n}` or `{"containing": "text"}`.
    private static func anchor(_ object: [String: Any], _ key: String, _ budget: inout Budget) throws
        -> NoteEdit.ParagraphAnchor
    {
        guard object[key] != nil else { throw fail("missing_\(key)", "\(key) is required.") }
        return try anchorValue(try nested(object, key), key, &budget)
    }

    private static func anchorValue(_ value: [String: Any], _ key: String, _ budget: inout Budget) throws
        -> NoteEdit.ParagraphAnchor
    {
        try NotesPrivate.reject(value, allowed: ["index", "containing"])
        switch (value["index"], value["containing"]) {
        case (.some, nil): return .index(try integer(value, "index", minimum: 0))
        case (nil, .some): return .containing(try text(value, "containing", &budget, limit: maxFindLength))
        default:
            throw fail("invalid_\(key)", "\(key) must have either index or containing, not both.")
        }
    }

    /// Text to find: `{"find", "in_paragraph"?, "occurrence"?}`.
    private static func match(_ value: [String: Any], _ budget: inout Budget) throws -> NoteEdit.TextMatch {
        try NotesPrivate.reject(value, allowed: ["find", "in_paragraph", "occurrence"])
        let find = try text(value, "find", &budget, limit: maxFindLength)
        let paragraph = value["in_paragraph"] == nil ? nil : try anchor(value, "in_paragraph", &budget)
        let occurrence = value["occurrence"] == nil ? nil : try integer(value, "occurrence", minimum: 1)
        return try NoteEdit.TextMatch(find, in: paragraph, occurrence: occurrence)
    }

    private static func selection(_ object: [String: Any], budget: inout Budget) throws -> NoteEdit.TextSelection {
        if let raw = object["range"], !(raw is NSNull) {
            guard object["find"] == nil, object["in_paragraph"] == nil, object["occurrence"] == nil else {
                throw fail(
                    "invalid_arguments",
                    "Pass range, or find with optional in_paragraph and occurrence, not both."
                )
            }
            guard let pair = raw as? [Any], pair.count == 2, let start = pair[0] as? NSNumber,
                let end = pair[1] as? NSNumber,
                CFGetTypeID(start) != CFBooleanGetTypeID(), CFGetTypeID(end) != CFBooleanGetTypeID(),
                let lower = Int(exactly: start), let upper = Int(exactly: end), lower >= 0, lower <= upper,
                upper < 10_000_000
            else {
                throw fail("invalid_range", "range must be [start, end], whole numbers from 0, with start at most end.")
            }
            return .range(lower ..< upper)
        }
        // The match's own properties; the edit's other properties were checked against its op.
        let own = object.filter { ["find", "in_paragraph", "occurrence"].contains($0.key) }
        return .match(try match(own, &budget))
    }

    private static let styles: [String: NoteEdit.NewParagraph.Style] = [
        "body": .body, "bulleted": .bulleted, "numbered": .numbered, "checklist": .checklist,
    ]

    private static func newParagraphs(_ object: [String: Any], _ budget: inout Budget) throws -> [NoteEdit.NewParagraph]
    {
        guard let raw = object["paragraphs"] as? [Any], !raw.isEmpty, raw.count <= maxParagraphs else {
            throw fail("invalid_paragraphs", "paragraphs must be an array of 1 to \(maxParagraphs) objects.")
        }
        return try raw.map { item in
            guard let value = item as? [String: Any] else {
                throw fail("invalid_paragraphs", "Each paragraph must be an object with text.")
            }
            try NotesPrivate.reject(value, allowed: ["text", "style", "checked"])
            let words = try text(value, "text", &budget, empty: true)
            var style = NoteEdit.NewParagraph.Style.body
            var name = "body"
            if let given = value["style"] {
                guard let given = given as? String, newParagraphStyleNames.contains(given) else {
                    throw fail(
                        "invalid_style",
                        "style must be one of: \(newParagraphStyleNames.joined(separator: ", "))."
                    )
                }
                name = given
                // The styles TopoText has no name for are written by the native planner, which reads the style from the call.
                style = styles[given] ?? .body
            }
            let checked = try NotesPrivate.bool(value, "checked") ?? false
            if checked, name != "checklist" {
                throw fail("invalid_arguments", "checked applies to checklist paragraphs only.")
            }
            return NoteEdit.NewParagraph(words, style: style, isChecked: checked)
        }
    }

    /// Where new paragraphs go: `{"end": true}`, `{"before": anchor}`, or `{"after": anchor}`.
    private static func position(_ object: [String: Any], _ budget: inout Budget) throws -> NoteEdit.ParagraphPosition {
        let value = try nested(object, "position")
        try NotesPrivate.reject(value, allowed: ["end", "before", "after"])
        guard value.count == 1 else {
            throw fail("invalid_position", "position must have exactly one of end, before, after.")
        }
        if value["end"] != nil {
            guard try NotesPrivate.bool(value, "end") == true else {
                throw fail("invalid_position", "end must be true.")
            }
            return .end
        }
        if value["before"] != nil { return .before(try anchor(value, "before", &budget)) }
        return .after(try anchor(value, "after", &budget))
    }

    // MARK: - TopoText's refusals

    /// A TopoText refusal as the tool's error. TopoText's own sentence holds none of the note's text.
    static func failure(_ error: NoteEditError) -> NotesPrivate.Failure {
        let said = error.errorDescription ?? "The edit could not be made."
        switch error {
        case .noteLocked:
            return fail("note_locked", "That note is password protected, so it cannot be edited.")
        case .unreadableContent:
            return fail(
                "note_not_editable_safely",
                "\(said) Nothing was written. Use notes_append_rich to add to it, or edit it in Notes."
            )
        case .unsupportedDocument:
            return fail("note_not_editable_safely", "\(said) Nothing was written.")
        case .paragraphNotFound:
            return fail(
                "paragraph_not_found",
                "\(said) Run the edits with dryRun for the paragraphs as the edits leave them. Indexes count as each edit applies."
            )
        case .ambiguousParagraph:
            return fail("ambiguous_paragraph", said)
        case .emptyMatchText, .invalidOccurrence, .attachmentCharacterInText:
            return fail("invalid_arguments", said)
        case .textNotFound:
            return fail("text_not_found", said)
        case .ambiguousText:
            return fail("ambiguous_text", said)
        case .occurrenceNotFound:
            return fail("occurrence_not_found", said)
        case .outOfBounds, .splitsCharacter:
            return fail("invalid_position", said)
        case .attachmentInRange:
            return fail("edit_would_delete_attachment", said)
        case .tableInRange, .tableInParagraph, .untypedAttachmentInParagraph, .insideAttachment:
            return fail("edit_touches_table_or_attachment", said)
        case .joinsParagraphs:
            return fail("edit_joins_paragraphs", said)
        case .lineFeedInText:
            return fail("use_insert_paragraphs", said)
        case .notChecklistItem:
            return fail("not_checklist_item", said)
        }
    }

    /// Any error that `edit` or the bridge can throw, as the tool's error.
    static func failure(_ error: any Error) -> any Error {
        if let error = error as? NoteEditError { return failure(error) }
        if error is NotesPrivate.Failure || error is NotesWriteError { return error }
        return fail(
            "edit_failed",
            "The edit could not be planned (\(error.localizedDescription)). Nothing was written."
        )
    }

    // MARK: - Paragraphs and the plan

    /// One paragraph of a note as the bridge reads it, from either side of an edit.
    struct Paragraph: Equatable, Sendable {
        /// The text without its line feed. An attachment is U+FFFC.
        var text: String
        /// What else makes two paragraphs the same: the bridge digests the paragraph's style, indent, checklist
        /// state, the addresses of its links, and the identifiers of its attachments, in order. It holds no offsets,
        /// so text that changes ahead of a link or an attachment doesn't make the paragraph a different one.
        /// Equal text and equal key mean that Notes needs no change there.
        var key: String
        /// The key with the offsets of links and attachments in it, which the read-back compares. Empty when it
        /// can't be known (the text of a paragraph that a native edit changed), and then it isn't compared.
        var fine: String
        var style: String
        var checked: Bool?
        var links: Int
        /// The type identifier of each attachment in the paragraph, in order.
        var attachmentTypes: [String]

        init(
            text: String,
            key: String,
            style: String = "body",
            checked: Bool? = nil,
            links: Int = 0,
            fine: String? = nil,
            attachmentTypes: [String] = []
        ) {
            self.text = text
            self.key = key
            self.fine = fine ?? key
            self.style = style
            self.checked = checked
            self.links = links
            self.attachmentTypes = attachmentTypes
        }

        init?(_ value: Any) {
            guard let object = value as? [String: Any], let text = object["text"] as? String,
                let key = object["key"] as? String
            else { return nil }
            self.init(
                text: text,
                key: key,
                style: object["style"] as? String ?? "body",
                checked: object["checked"] as? Bool,
                links: (object["links"] as? NSNumber)?.intValue ?? 0,
                fine: object["fine"] as? String,
                attachmentTypes: object["uti"] as? [String] ?? []
            )
        }
    }

    static func paragraphs(from value: Any?) throws -> [Paragraph] {
        guard let list = value as? [Any], !list.isEmpty else {
            throw fail("bridge_failed", "The NotesShared bridge gave no paragraphs.")
        }
        return try list.map {
            guard let paragraph = Paragraph($0) else {
                throw fail("bridge_failed", "The bridge gave a paragraph without its text.")
            }
            return paragraph
        }
    }

    /// A range of the note's text that Notes replaces with a range of the edited text, in UTF-16 units.
    struct Hunk: Equatable, Sendable {
        var location: Int
        var length: Int
        var afterLocation: Int
        var afterLength: Int
    }

    struct DiffEntry: Equatable, Sendable {
        enum Op: String, Sendable { case replace, insert, delete, restyle }
        var op: Op
        /// Counted over the edited note, from 0. For a delete, the paragraph that now stands there.
        var paragraph: Int
        var before: String?
        var after: String?
        var style: String?
        var checked: Bool?
    }

    struct Plan: Equatable, Sendable {
        /// Applied in this order, which is from the end of the note to its start, so that earlier ranges stay valid.
        var hunks: [Hunk]
        var diff: [DiffEntry]
    }

    private struct Layout {
        var starts: [Int] = []
        var lengths: [Int] = []
        var units: [UInt16] = []
        init(_ paragraphs: [Paragraph]) {
            for (index, paragraph) in paragraphs.enumerated() {
                if index > 0 { units.append(0x0A) }
                starts.append(units.count)
                let own = Array(paragraph.text.utf16)
                lengths.append(own.count)
                units.append(contentsOf: own)
            }
        }
        func contentEnd(_ index: Int) -> Int { starts[index] + lengths[index] }
    }

    private static func identical(_ left: Paragraph, _ right: Paragraph) -> Bool {
        left.key == right.key && left.text == right.text
    }

    private static func isLead(_ unit: UInt16) -> Bool { UTF16.isLeadSurrogate(unit) }
    private static func isTrail(_ unit: UInt16) -> Bool { UTF16.isTrailSurrogate(unit) }

    /// Turns the difference between the note's paragraphs and the edited paragraphs into range edits.
    ///
    /// Paragraphs that are equal never enter a hunk. Within a changed pair the common start and end of the text
    /// are kept, at the boundaries of whole Unicode scalars. A hunk never covers an attachment (U+FFFC); the plan
    /// is refused instead. The plan is checked by applying it to the text, so a plan that can't give the edited text is
    /// refused with `edit_mismatch` rather than written.
    static func plan(
        before given: [Paragraph],
        after edited: [Paragraph],
        wholeParagraph: Bool = false
    ) throws -> Plan {
        guard !given.isEmpty, !edited.isEmpty else { throw fail("edit_mismatch", "The note has no paragraphs.") }
        let before = markedTail(given), after = markedTail(edited)
        let old = Layout(before), new = Layout(after)
        let difference = after.difference(from: before, by: identical)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }

        var hunks: [Hunk] = []
        var diff: [DiffEntry] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            guard removed.contains(i) || inserted.contains(j) else {
                i += 1
                j += 1
                continue
            }
            let firstOld = i, firstNew = j
            while i < before.count, removed.contains(i) { i += 1 }
            while j < after.count, inserted.contains(j) { j += 1 }
            // When the two sides have different numbers of paragraphs, pairing them by position can pair a paragraph that
            // holds an attachment with an unrelated one (a paragraph inserted ahead of it), and then plan to replace it.
            // A paragraph with attachments is instead paired with the paragraph of the same key and attachment count.
            var anchors: [(Int, Int)] = []
            if i - firstOld != j - firstNew {
                var next = firstNew
                for b in firstOld ..< i where before[b].text.contains("\u{FFFC}") {
                    let marks = before[b].text.filter { $0 == "\u{FFFC}" }.count
                    if let a = (next ..< j).first(where: {
                        after[$0].key == before[b].key && after[$0].text.filter { $0 == "\u{FFFC}" }.count == marks
                    }) {
                        anchors.append((b, a))
                        next = a + 1
                    }
                }
            }
            func pairUp(_ b: Int, _ a: Int) throws {
                guard !identical(before[b], after[a]) else { return }
                hunks.append(
                    contentsOf: try pairHunks(
                        b,
                        a,
                        before: before,
                        after: after,
                        old: old,
                        new: new,
                        wholeParagraph: wholeParagraph
                    )
                )
                let textChanged = before[b].text != after[a].text
                diff.append(
                    DiffEntry(
                        op: textChanged ? .replace : .restyle,
                        paragraph: a,
                        before: before[b].text,
                        after: after[a].text,
                        style: after[a].style,
                        checked: after[a].checked
                    )
                )
            }
            func group(_ firstOld: Int, _ i: Int, _ firstNew: Int, _ j: Int) throws {
                // The note's empty last paragraph, which the edited document fills with paragraphs added at the end of the
                // note: the edited document has no empty paragraph after them. The tail has no line feed to replace and
                // nothing after it, so those paragraphs, whatever their number or style, go in where it was.
                let tailTaken =
                    i == before.count && before.count > 1 && before[i - 1].text.isEmpty
                    && removed.contains(i - 1) && j == after.count && j - firstNew >= i - firstOld
                let paired = tailTaken ? i - firstOld - 1 : min(i - firstOld, j - firstNew)
                for k in 0 ..< paired {
                    try pairUp(firstOld + k, firstNew + k)
                }
                if tailTaken {
                    let a0 = firstNew + paired
                    hunks.append(
                        Hunk(
                            location: old.units.count,
                            length: 0,
                            afterLocation: new.starts[a0],
                            afterLength: new.units.count - new.starts[a0]
                        )
                    )
                    for a in a0 ..< j {
                        diff.append(
                            DiffEntry(
                                op: .insert,
                                paragraph: a,
                                before: nil,
                                after: after[a].text,
                                style: after[a].style,
                                checked: after[a].checked
                            )
                        )
                    }
                } else if j - firstNew > paired {
                    let (a0, a1) = (firstNew + paired, j)
                    hunks.append(try insertionHunk(at: firstOld + paired, after: a0 ..< a1, old: old, new: new))
                    for a in a0 ..< a1 {
                        diff.append(
                            DiffEntry(
                                op: .insert,
                                paragraph: a,
                                before: nil,
                                after: after[a].text,
                                style: after[a].style,
                                checked: after[a].checked
                            )
                        )
                    }
                } else if i - firstOld > paired {
                    let (b0, b1) = (firstOld + paired, i)
                    hunks.append(deletionHunk(b0 ..< b1, old: old))
                    for b in b0 ..< b1 {
                        diff.append(
                            DiffEntry(
                                op: .delete,
                                paragraph: min(firstNew + paired, after.count - 1),
                                before: before[b].text,
                                after: nil,
                                style: before[b].style,
                                checked: before[b].checked
                            )
                        )
                    }
                }
            }
            var (o, n) = (firstOld, firstNew)
            for (b, a) in anchors + [(i, j)] {
                if o < b || n < a { try group(o, b, n, a) }
                if b < i { try pairUp(b, a) }
                (o, n) = (b + 1, a + 1)
            }
        }

        let ordered = hunks.sorted { ($0.location + $0.length, $0.location) > ($1.location + $1.length, $1.location) }
        try check(ordered, old: old, new: new)
        return Plan(hunks: ordered, diff: diff.sorted { $0.paragraph < $1.paragraph })
    }

    /// The paragraphs with an empty last paragraph, the one after a final line feed, marked as the tail.
    ///
    /// That paragraph has no character to carry a style, so its key says nothing an edit can change. Left as it
    /// was, its key can equal the key of an empty paragraph in the middle of the note, and the diff may then pair
    /// the tail with that one instead of with the other note's tail. The pair differs in key, the tail has no line
    /// feed to restyle, and the edit was refused as "the style of an empty last paragraph". Marked, a tail only
    /// ever matches a tail.
    private static func markedTail(_ paragraphs: [Paragraph]) -> [Paragraph] {
        guard paragraphs.count > 1, paragraphs[paragraphs.count - 1].text.isEmpty else { return paragraphs }
        var marked = paragraphs
        marked[marked.count - 1].key = "tail"
        return marked
    }

    /// The edited paragraphs with an empty last paragraph given the note's own key when the note also ends in one,
    /// which is the key that the saved note still has there after the edit, and so the one the read-back expects.
    static func settledTail(before: [Paragraph], after: [Paragraph]) -> [Paragraph] {
        guard let last = before.last, let edited = after.last, before.count > 1, after.count > 1,
            last.text.isEmpty, edited.text.isEmpty, last.key != edited.key
        else { return after }
        var settled = after
        settled[settled.count - 1].key = last.key
        settled[settled.count - 1].fine = last.fine
        return settled
    }

    /// The ranges that turn paragraph `b` of the note into paragraph `a` of the edited note.
    private static func pairHunks(
        _ b: Int,
        _ a: Int,
        before: [Paragraph],
        after: [Paragraph],
        old: Layout,
        new: Layout,
        wholeParagraph: Bool
    ) throws -> [Hunk] {
        let location = old.starts[b], length = old.lengths[b]
        let afterLocation = new.starts[a], afterLength = new.lengths[a]
        guard before[b].key == after[a].key else {
            var length = length, afterLength = afterLength
            if length == 0 || afterLength == 0 {
                // A style change has to replace characters. An empty paragraph's only one is its line feed.
                guard b + 1 < before.count, a + 1 < after.count else {
                    throw fail(
                        "edit_mismatch",
                        "The edit would change the style of the note's empty last paragraph (the one after a final line feed), which has no character to carry a style. Add text to it first, or insert paragraphs at the end."
                    )
                }
                length += 1
                afterLength += 1
            }
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        // A paragraph with no link or attachment is replaced whole when TopoText's document gives the new text, so
        // that every character takes the attributes that document gave it. Trimming the shared start and end would
        // leave a changed paragraph's last characters in the old trailing run (a bold ")" that the edit replaced).
        if wholeParagraph, before[b].links == 0, after[a].links == 0,
            !Array(old.units[location ..< location + length]).contains(0xFFFC),
            !Array(new.units[afterLocation ..< afterLocation + afterLength]).contains(0xFFFC)
        {
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        // The same style: only the text between the shared start and end of each stretch changes.
        // An attachment (U+FFFC) splits a paragraph into stretches, so text on both sides of one can change
        // without a range ever covering it. Unequal numbers of attachments leave one stretch, which is refused.
        let own = Array(old.units[location ..< location + length]),
            other = Array(new.units[afterLocation ..< afterLocation + afterLength])
        let stretches = [own, other].map { units -> [Range<Int>] in
            var out: [Range<Int>] = []
            var start = 0
            for (index, unit) in units.enumerated() where unit == 0xFFFC {
                out.append(start ..< index)
                start = index + 1
            }
            out.append(start ..< units.count)
            return out
        }
        guard stretches[0].count == stretches[1].count else {
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        var hunks: [Hunk] = []
        for (mine, theirs) in zip(stretches[0], stretches[1]) {
            let (x, y) = (Array(own[mine]), Array(other[theirs]))
            if x == y { continue }
            var prefix = 0
            while prefix < min(x.count, y.count), x[prefix] == y[prefix] { prefix += 1 }
            // Not in the middle of a surrogate pair, which is one character.
            while prefix > 0, isLead(x[prefix - 1]) { prefix -= 1 }
            var suffix = 0
            while suffix < min(x.count, y.count) - prefix, x[x.count - 1 - suffix] == y[y.count - 1 - suffix] {
                suffix += 1
            }
            while suffix > 0, isTrail(x[x.count - suffix]) { suffix -= 1 }
            hunks.append(
                Hunk(
                    location: location + mine.lowerBound + prefix,
                    length: x.count - prefix - suffix,
                    afterLocation: afterLocation + theirs.lowerBound + prefix,
                    afterLength: y.count - prefix - suffix
                )
            )
        }
        return hunks
    }

    /// New paragraphs `new` before the paragraph `index` of the note, or at its end when `index` is past the last.
    private static func insertionHunk(at index: Int, after range: Range<Int>, old: Layout, new: Layout) throws -> Hunk {
        let end = range.upperBound < new.starts.count ? new.starts[range.upperBound] : new.units.count
        if index < old.starts.count {
            return Hunk(
                location: old.starts[index],
                length: 0,
                afterLocation: new.starts[range.lowerBound],
                afterLength: end - new.starts[range.lowerBound]
            )
        }
        // At the end of the note, whose last paragraph has no line feed, the line feed that precedes the new ones goes with them.
        guard range.lowerBound > 0 else { throw fail("edit_mismatch", "New paragraphs have nothing before them.") }
        let start = new.starts[range.lowerBound] - 1
        return Hunk(location: old.units.count, length: 0, afterLocation: start, afterLength: new.units.count - start)
    }

    /// The paragraphs `range` of the note, with a line feed each. At the end of the note, the line feed before them goes instead.
    private static func deletionHunk(_ range: Range<Int>, old: Layout) -> Hunk {
        if range.upperBound < old.starts.count {
            return Hunk(
                location: old.starts[range.lowerBound],
                length: old.starts[range.upperBound] - old.starts[range.lowerBound],
                afterLocation: 0,
                afterLength: 0
            )
        }
        let start = range.lowerBound > 0 ? old.starts[range.lowerBound] - 1 : 0
        return Hunk(location: start, length: old.units.count - start, afterLocation: 0, afterLength: 0)
    }

    private static func check(_ ordered: [Hunk], old: Layout, new: Layout) throws {
        for hunk in ordered {
            let removed = old.units[hunk.location ..< hunk.location + hunk.length]
            let added = new.units[hunk.afterLocation ..< hunk.afterLocation + hunk.afterLength]
            if removed.contains(0xFFFC) || added.contains(0xFFFC) {
                throw fail(
                    "edit_would_touch_attachment",
                    "The edit would delete, add or move an attachment, a tag, or a link card (U+FFFC), which an edit never does. Nothing was written. Change only the text beside it, keeping the U+FFFC marks where they are."
                )
            }
        }
        var text = old.units
        var edge = Int.max
        for hunk in ordered {
            guard hunk.location + hunk.length <= edge else {
                throw fail("edit_mismatch", "The planned changes overlap, so nothing was written.")
            }
            edge = hunk.location
            text.replaceSubrange(
                hunk.location ..< hunk.location + hunk.length,
                with: new.units[hunk.afterLocation ..< hunk.afterLocation + hunk.afterLength]
            )
        }
        guard text == new.units else {
            throw fail("edit_mismatch", "The planned changes do not give the edited text, so nothing was written.")
        }
    }

    // MARK: - The preview

    static func textHash(_ paragraphs: [Paragraph]) -> String {
        hash(Layout(paragraphs).units)
    }

    /// A digest of the UTF-16 code units, which the bridge computes the same way (its text digest).
    static func hash(_ units: [UInt16]) -> String {
        let bytes = units.withUnsafeBytes { Data($0) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// The paragraphs as the edit API counts them, which leaves out an empty last paragraph after a line feed.
    private static func counted(_ paragraphs: [Paragraph]) -> [Paragraph] {
        guard paragraphs.count > 1, paragraphs.last?.text.isEmpty == true else { return paragraphs }
        return Array(paragraphs.dropLast())
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    /// What a dry run returns, and what a write returns about its plan.
    static func preview(
        id: String,
        before: [Paragraph],
        after: [Paragraph],
        plan: Plan,
        baseContentHash: String,
        dryRun: Bool
    ) -> [String: Any] {
        let shown = counted(after)
        let entry: (DiffEntry) -> [String: Any] = { change in
            var out: [String: Any] = ["op": change.op.rawValue, "paragraph": change.paragraph]
            if let text = change.before { out["before"] = clip(text, previewParagraphTextLimit) }
            if let text = change.after { out["after"] = clip(text, previewParagraphTextLimit) }
            if let style = change.style { out["style"] = style }
            if let checked = change.checked { out["checked"] = checked }
            return out
        }
        var out: [String: Any] = [
            "id": id,
            "changed": !plan.hunks.isEmpty,
            "dryRun": dryRun,
            "baseContentHash": baseContentHash,
            "paragraphsBefore": counted(before).count,
            "paragraphsAfter": shown.count,
            "diff": plan.diff.map(entry),
            "paragraphs": shown.prefix(previewParagraphLimit).enumerated().map { index, paragraph -> [String: Any] in
                var out: [String: Any] = [
                    "index": index, "style": paragraph.style, "text": clip(paragraph.text, previewParagraphTextLimit),
                ]
                if let checked = paragraph.checked { out["checked"] = checked }
                return out
            },
            "attachmentsKept": after.reduce(0) { $0 + $1.text.utf16.filter { $0 == 0xFFFC }.count },
            "linksKept": after.reduce(0) { $0 + $1.links },
        ]
        if shown.count > previewParagraphLimit { out["paragraphsTruncated"] = true }
        let result = after.map(\.text).joined(separator: "\n")
        if result.count < previewTextLimit { out["resultText"] = result }
        return out
    }

    // MARK: - Running a call

    /// What TopoText refuses that the native planner can write, because it knows the paragraph's attachments.
    private static func nativeCanPlan(_ error: any Error) -> Bool {
        guard let error = error as? NoteEditError else { return false }
        switch error {
        case .untypedAttachmentInParagraph, .attachmentInRange, .attachmentCharacterInText, .insideAttachment:
            return true
        default:
            return false
        }
    }

    /// A format once its paragraph and text range are known.
    struct ResolvedFormat: Equatable {
        var paragraph: Int
        var format: Format
        /// The range of the paragraph's text that a run change touches, in UTF-16 units from the paragraph's start.
        var start: Int
        var length: Int
    }

    /// The paragraph and range that each format names, in the note as the text edits leave it.
    static func resolve(_ formats: [Format], in paragraphs: [Paragraph]) throws -> [ResolvedFormat] {
        let shown = counted(paragraphs)
        return try formats.map { format in
            let index: Int
            switch format.paragraph {
            case .index(let given):
                guard shown.indices.contains(given) else {
                    throw fail(
                        "paragraph_not_found",
                        "The note has \(shown.count) paragraphs after the text edits; paragraph indexes start at 0 and count the note as the text edits leave it."
                    )
                }
                index = given
            case .containing(let text):
                let hits = shown.indices.filter { shown[$0].text.contains(text) }
                guard let first = hits.first else {
                    throw fail("paragraph_not_found", "No paragraph contains that text.")
                }
                guard hits.count == 1 else {
                    throw fail("ambiguous_paragraph", "More than one paragraph contains that text. Use its index.")
                }
                index = first
            }
            if shown[index].attachmentTypes.contains(NativeNotesEdit.tableType) {
                throw fail(
                    "edit_touches_table_or_attachment",
                    "That paragraph is a table, which takes neither text nor a style. Change the paragraphs around it."
                )
            }
            let units = Array(shown[index].text.utf16)
            guard let find = format.find else {
                return ResolvedFormat(paragraph: index, format: format, start: 0, length: units.count)
            }
            let text = shown[index].text as NSString
            var found: [NSRange] = []
            var begin = 0
            while begin < text.length {
                let match = text.range(
                    of: find,
                    options: [],
                    range: NSRange(location: begin, length: text.length - begin)
                )
                guard match.location != NSNotFound, match.length > 0 else { break }
                found.append(match)
                begin = match.location + 1
            }
            guard !found.isEmpty else { throw fail("text_not_found", "That text is not in the paragraph.") }
            let chosen: NSRange
            if let occurrence = format.occurrence {
                guard occurrence <= found.count else {
                    throw fail(
                        "occurrence_not_found",
                        "The text matches \(found.count) times in that paragraph, so there is no occurrence \(occurrence)."
                    )
                }
                chosen = found[occurrence - 1]
            } else {
                guard found.count == 1 else {
                    throw fail(
                        "ambiguous_text",
                        "The text matches \(found.count) times in that paragraph. Say which with occurrence."
                    )
                }
                chosen = found[0]
            }
            return ResolvedFormat(paragraph: index, format: format, start: chosen.location, length: chosen.length)
        }
    }

    /// The preview entry for one format, and whether it changes anything. A bold, italic, underline, strikethrough or
    /// link change is counted as a change, because the paragraph's current runs aren't part of the paragraph list.
    private static func describe(_ resolved: ResolvedFormat, in paragraphs: [Paragraph]) -> ([String: Any], Bool) {
        let format = resolved.format, paragraph = counted(paragraphs)[resolved.paragraph]
        var out: [String: Any] = [
            "paragraph": resolved.paragraph, "text": clip(paragraph.text, previewParagraphTextLimit),
            "styleBefore": paragraph.style,
        ]
        var changed = false
        if let style = format.style {
            out["styleAfter"] = style
            out["clearBold"] = format.clearBold
            changed = changed || paragraph.style != style || format.clearBold
        }
        if let checked = format.checked {
            out["checked"] = checked
            changed = changed || paragraph.checked != checked
        }
        if let find = format.find { out["find"] = clip(find, previewParagraphTextLimit) }
        for (name, value) in [
            ("bold", format.bold), ("italic", format.italic), ("underline", format.underline),
            ("strikethrough", format.strikethrough),
        ] {
            if let value {
                out[name] = value
                changed = true
            }
        }
        if let link = format.link {
            out["link"] = link.bridgeValue
            changed = true
        }
        out["changed"] = changed
        return (out, changed)
    }

    private static func formatArguments(_ resolved: [ResolvedFormat]) -> [[String: Any]] {
        resolved.map { item in
            var out: [String: Any] = ["paragraph": item.paragraph, "start": item.start, "length": item.length]
            let format = item.format
            if let style = format.style { out["style"] = style }
            if format.clearBold { out["clearBold"] = true }
            if let checked = format.checked { out["checked"] = checked }
            for (name, value) in [
                ("bold", format.bold), ("italic", format.italic), ("underline", format.underline),
                ("strikethrough", format.strikethrough),
            ] {
                if let value { out[name] = value }
            }
            if let link = format.link { out["link"] = link.bridgeValue }
            return out
        }
    }

    /// Everything a call does, with the bridge and TopoText's editor passed in so that tests can stand in for them.
    ///
    /// A dry run reads and plans only. A write checks the content hash and the note's revision first, plans
    /// against exactly the bytes the bridge read, and has the bridge refuse the write if those bytes or the
    /// note's text have changed by then.
    static func run(
        arguments: [String: Any],
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        editor: any NotesEditing,
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) async throws -> [String: Any] {
        let parsed = try parse(arguments)
        if let object = parsed.objectEdit {
            return try await runObject(
                object,
                parsed: parsed,
                defaults: defaults,
                bridge: bridge,
                runner: runner,
                attachmentGuard: attachmentGuard
            )
        }
        if !parsed.dryRun, !NotesWriteTools.writesEnabled(in: defaults) {
            throw fail("writes_disabled", NotesPrivate.writesDisabledMessage)
        }
        let held = try await NotesPrivate.holdingRevisions(
            NotesPrivate.Request(
                action: "edit_snapshot",
                args: ["id": parsed.id],
                expectedHashes: [parsed.id: parsed.expectedHash]
            ),
            bridge: bridge,
            runner: runner
        )
        let snapshot = try await bridge(held)
        guard let scriptID = snapshot["id"] as? String, let identifier = snapshot["identifier"] as? String,
            let encoded = snapshot["dataBase64"] as? String, let data = Data(base64Encoded: encoded),
            let dataDigest = snapshot["dataSHA256"] as? String
        else {
            throw fail("bridge_failed", "The NotesShared bridge gave no stored note to plan against.")
        }
        let before = try paragraphs(from: snapshot["paragraphs"])

        // The text edits: TopoText plans them on the stored bytes; the native planner on the paragraphs when TopoText
        // refuses something it can write, or when the call needs something TopoText has no name for.
        var edited: Data?
        var native: NativeNotesEdit.Result?
        let after: [Paragraph]
        if parsed.edits.isEmpty {
            after = before
        } else {
            let wantsNative =
                !parsed.paragraphStyles.isEmpty || parsed.carriesAttachmentMarks || !parsed.keepingAttachments.isEmpty
            if !wantsNative {
                do { edited = try await editor.edit(data, noteIdentifier: identifier, applying: parsed.edits) } catch {
                    guard nativeCanPlan(error) else { throw failure(error) }
                }
            }
            if let edited {
                let decoded = try await bridge(
                    NotesPrivate.Request(action: "edit_decode", args: ["dataBase64": edited.base64EncodedString()])
                )
                after = settledTail(before: before, after: try paragraphs(from: decoded["paragraphs"]))
            } else {
                let planned = try NativeNotesEdit.apply(
                    parsed.edits,
                    paragraphStyles: parsed.paragraphStyles,
                    keepingAttachments: parsed.keepingAttachments,
                    to: before
                )
                native = planned
                after = settledTail(before: before, after: planned.after)
            }
        }
        let plan = try plan(before: before, after: after, wholeParagraph: edited != nil)
        let resolved = try resolve(parsed.formats + (native?.formats ?? []), in: after)
        let described = resolved.map { describe($0, in: after) }
        let formatsChange = described.contains { $0.1 }

        var shown = preview(
            id: scriptID,
            before: before,
            after: after,
            plan: plan,
            baseContentHash: parsed.expectedHash,
            dryRun: parsed.dryRun
        )
        if !resolved.isEmpty {
            shown["formats"] = described.map(\.0)
            shown["changed"] = !plan.hunks.isEmpty || formatsChange
        }
        if native != nil { shown["planner"] = "native" }
        shown["replicasBefore"] = NotesPrivate.countOrUnknown(snapshot["replicas"])
        if parsed.dryRun { return shown }
        if plan.hunks.isEmpty, !formatsChange {
            return NotesPrivate.shape(shown.merging(["verified": true]) { _, new in new }, isWrite: true)
        }

        var hunkArguments: [[String: Any]] = []
        for hunk in plan.hunks {
            var item: [String: Any] = [
                "location": hunk.location, "length": hunk.length, "afterLocation": hunk.afterLocation,
                "afterLength": hunk.afterLength,
            ]
            if let native {
                item["segments"] = NativeNotesEdit.segments(
                    for: hunk,
                    before: before,
                    after: native.after,
                    origins: native.origins
                ).map { segment -> [String: Any] in
                    var out: [String: Any] = ["length": segment.length, "source": segment.source ?? -1]
                    if let style = segment.style { out["style"] = style }
                    if let checked = segment.checked { out["checked"] = checked }
                    return out
                }
            }
            hunkArguments.append(item)
        }
        var args: [String: Any] = [
            "id": parsed.id,
            "mode": edited != nil ? "topotext" : native != nil ? "native" : "none",
            "baseDataSHA256": dataDigest,
            "beforeTextSHA256": textHash(before),
            "afterTextSHA256": textHash(after),
            "hunks": hunkArguments,
            "after": after.map { ["text": $0.text, "key": $0.key, "fine": $0.fine] },
            "formats": formatArguments(resolved),
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString,
            "linkify": parsed.linkify,
        ]
        if let edited { args["dataBase64"] = edited.base64EncodedString() }
        if native != nil { args["afterText"] = after.map(\.text).joined(separator: "\n") }
        args["expectedRevisions"] = held.args["expectedRevisions"]
        let written = try await bridge(NotesPrivate.Request(action: "edit_apply", args: args))
        var out = shown
        for (key, value) in written { out[key] = value }
        out["dryRun"] = false
        out["replicasAfter"] = NotesPrivate.countOrUnknown(written["replicasAfter"])
        out["cloudSync"] = NotesPrivate.cloudSync(from: written["cloudSync"])
        // The hash to give the next edit, read the way notes_get reads it.
        if let current = try? await NotesOrganizeTools.fetchNote(scriptID, runner: runner) {
            out["contentHash"] = current.contentHash
        }
        return NotesPrivate.shape(out, isWrite: true)
    }
}

// MARK: - Tables and attachments

extension NotesEdit {
    /// An edit to a table's cell or to an attachment, made through Notes' own code by the bridge's `edit_object`.
    enum ObjectEdit: Equatable {
        case setCell(table: TableReference, row: Int, column: Int, text: String)
        /// New rows before row `at`, or after the last row when `at` is nil.
        case insertRows(table: TableReference, rows: [[String]], at: Int?)
        case deleteAttachment(String)
        case moveAttachment(String, to: NoteEdit.ParagraphAnchor, after: Bool)
        case insertAttachment(AttachmentSource, to: NoteEdit.ParagraphAnchor?, after: Bool)

        var op: String {
            switch self {
            case .setCell: return "set_cell"
            case .insertRows: return "insert_rows"
            case .deleteAttachment: return "delete_attachment"
            case .moveAttachment: return "move_attachment"
            case .insertAttachment: return "insert_attachment"
            }
        }
    }

    /// A table: its number among the note's tables (from 0, in the order of the text), or its attachment id.
    enum TableReference: Equatable {
        case index(Int)
        case attachment(String)
    }

    /// The file for `insert_attachment`: a path inside the attachments folder, or base64 contents with a file name.
    enum AttachmentSource: Equatable {
        case path(String)
        case base64(String, filename: String)
    }

    static let maxCellLength = 10_000
    static let maxBase64Length = (NotesAttachmentStaging.maximumBytes / 3 + 1) * 4 + 1_024

    /// An attachment's id: the UUID that notes_structure lists as an object's identifier, or the x-coredata:// id of
    /// an ICAttachment from notes_list_attachments.
    static func attachmentID(_ object: [String: Any]) throws -> String {
        guard let raw = object["attachment"] as? String else {
            throw fail(
                "missing_attachment",
                "attachment is required: the attachment's identifier from notes_structure."
            )
        }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: id) != nil { return id }
        if id.hasPrefix("x-coredata://"), id.contains("/ICAttachment/"), id.count <= 600 { return id }
        throw fail(
            "invalid_attachment",
            "attachment must be an attachment's identifier (a UUID, listed by notes_structure) or its x-coredata://…/ICAttachment/pN id."
        )
    }

    private static func place(_ object: [String: Any]) throws -> Bool {
        guard let raw = object["place"] else { return true }
        guard let value = raw as? String, ["before", "after"].contains(value) else {
            throw fail("invalid_place", "place must be before or after.")
        }
        return value == "after"
    }

    /// The table an edit names: `table` (its number, from 0) or `attachment` (its id), not both.
    private static func tableReference(_ object: [String: Any], op: String) throws -> TableReference {
        switch (object["table"], object["attachment"]) {
        case (.some, nil): return .index(try integer(object, "table", minimum: 0))
        case (nil, .some): return .attachment(try attachmentID(object))
        default:
            throw fail(
                "invalid_table",
                "\(op) takes table (its number, from 0) or attachment (its id), not both."
            )
        }
    }

    private static func objectEdit(_ object: [String: Any], op: String, budget: inout Budget) throws -> ObjectEdit {
        try NotesPrivate.reject(object, allowed: (opProperties[op] ?? []).union(["op"]))
        switch op {
        case "insert_rows":
            let rows = try NotesPrivate.tableRows(object)
            for cell in rows.joined() { try budget.spend(cell) }
            let at = object["at"] == nil ? nil : try integer(object, "at", minimum: 0)
            return .insertRows(table: try tableReference(object, op: op), rows: rows, at: at)
        case "set_cell":
            return .setCell(
                table: try tableReference(object, op: op),
                row: try integer(object, "row", minimum: 0),
                column: try integer(object, "column", minimum: 0),
                text: try text(object, "text", &budget, empty: true, limit: maxCellLength)
            )
        case "delete_attachment":
            return .deleteAttachment(try attachmentID(object))
        case "move_attachment":
            return .moveAttachment(
                try attachmentID(object),
                to: try anchor(object, "paragraph", &budget),
                after: try place(object)
            )
        default:
            let source: AttachmentSource
            switch (object["path"] as? String, object["base64"] as? String) {
            case (let path?, nil):
                guard object["filename"] == nil else {
                    throw fail("invalid_arguments", "filename goes with base64, not with path.")
                }
                guard path.hasPrefix("/"), path.utf16.count <= 4_096 else {
                    throw fail(
                        "invalid_path",
                        "path must be the absolute path of a file inside the attachments folder."
                    )
                }
                source = .path(path)
            case (nil, let encoded?):
                guard encoded.utf16.count <= maxBase64Length else {
                    throw fail(
                        "invalid_base64",
                        "The file can have at most \(NotesAttachmentStaging.maximumBytes / 1024 / 1024) MB."
                    )
                }
                guard let name = object["filename"] as? String else {
                    throw fail(
                        "missing_filename",
                        "filename is required with base64: the file's name with its extension."
                    )
                }
                do { source = .base64(encoded, filename: try NotesAttachmentStaging.safeFilename(name)) } catch {
                    throw fail("invalid_filename", "filename must be a file name without folders.")
                }
            default:
                throw fail("invalid_arguments", "insert_attachment takes path, or base64 with filename.")
            }
            let to = object["paragraph"] == nil ? nil : try anchor(object, "paragraph", &budget)
            if to == nil, object["place"] != nil {
                throw fail(
                    "invalid_arguments",
                    "place goes with paragraph. Without one, the attachment goes at the end."
                )
            }
            return .insertAttachment(source, to: to, after: try place(object))
        }
    }

    /// The number of the paragraph an anchor names in the note as it is, counted as notes_structure counts them.
    static func paragraphIndex(_ anchor: NoteEdit.ParagraphAnchor, in paragraphs: [Paragraph]) throws -> Int {
        let shown =
            paragraphs.count > 1 && paragraphs.last?.text.isEmpty == true
            ? Array(paragraphs.dropLast()) : paragraphs
        switch anchor {
        case .index(let given):
            guard shown.indices.contains(given) else {
                throw fail(
                    "paragraph_not_found",
                    "The note has \(shown.count) paragraphs; paragraph indexes start at 0."
                )
            }
            return given
        case .containing(let text):
            let hits = shown.indices.filter { shown[$0].text.contains(text) }
            guard let first = hits.first else { throw fail("paragraph_not_found", "No paragraph contains that text.") }
            guard hits.count == 1 else {
                throw fail("ambiguous_paragraph", "More than one paragraph contains that text. Use its index.")
            }
            return first
        }
    }

    /// How many attachments with content (not tags, mentions or note links) the paragraphs hold.
    static func contentAttachmentCount(_ paragraphs: [Paragraph]) -> Int {
        paragraphs.flatMap(\.attachmentTypes).filter { !$0.hasPrefix("com.apple.notes.inlinetextattachment") }.count
    }

    /// Runs one object edit. A dry run checks and describes it through the bridge and writes nothing. A write backs the
    /// note's attachment rows up first (and, for a cell or a deleted table, the table's text; for a deleted attachment,
    /// its file), has the bridge make the change and read it back, and then reads the attachment rows again, clearing a
    /// mark Notes puts on one that was kept.
    ///
    /// Unlike text edits, an object edit is refused while "Allow tools that make changes" is off, dry run or not.
    static func runObject(
        _ object: ObjectEdit,
        parsed: Parsed,
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> [String: Any] {
        guard NotesWriteTools.writesEnabled(in: defaults) else {
            throw fail("writes_disabled", NotesPrivate.writesDisabledMessage)
        }
        let held = try await NotesPrivate.holdingRevisions(
            NotesPrivate.Request(
                action: "edit_snapshot",
                args: ["id": parsed.id],
                expectedHashes: [parsed.id: parsed.expectedHash]
            ),
            bridge: bridge,
            runner: runner
        )
        let snapshot = try await bridge(held)
        guard let scriptID = snapshot["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no note to edit.")
        }
        let before = try paragraphs(from: snapshot["paragraphs"])
        var args: [String: Any] = [
            "id": parsed.id, "op": object.op, "beforeTextSHA256": textHash(before),
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString, "linkify": parsed.linkify,
        ]
        args["expectedRevisions"] = held.args["expectedRevisions"]
        var staged: URL?
        defer { staged.map { try? FileManager.default.removeItem(at: $0) } }
        switch object {
        case .setCell(let table, let row, let column, let text):
            switch table {
            case .index(let index): args["table"] = index
            case .attachment(let id): args["attachment"] = id
            }
            args["row"] = row
            args["column"] = column
            args["text"] = text
        case .insertRows(let table, let rows, let at):
            switch table {
            case .index(let index): args["table"] = index
            case .attachment(let id): args["attachment"] = id
            }
            args["rows"] = rows
            if let at { args["at"] = at }
        case .deleteAttachment(let id):
            args["attachment"] = id
        case .moveAttachment(let id, let to, let after):
            args["attachment"] = id
            args["paragraph"] = try paragraphIndex(to, in: before)
            args["after"] = after
        case .insertAttachment(let source, let to, let after):
            if let to { args["paragraph"] = try paragraphIndex(to, in: before) }
            args["after"] = after
            switch source {
            case .path(let path):
                do {
                    args["path"] = try NotesAttachmentFolder.resolveExisting(path)
                } catch {
                    throw fail("invalid_path", error.localizedDescription)
                }
            case .base64(let encoded, let filename):
                let file: URL
                do { file = try NotesAttachmentStaging.stage(base64: encoded, filename: filename) } catch {
                    throw fail("invalid_base64", error.localizedDescription)
                }
                staged = file.deletingLastPathComponent()
                args["path"] = file.path
            }
        }

        // The bridge checks the edit and says what it would do, without writing.
        var planArgs = args
        planArgs["dryRun"] = true
        var plan = try await bridge(NotesPrivate.Request(action: "edit_object", args: planArgs))
        plan["replicasBefore"] = NotesPrivate.countOrUnknown(snapshot["replicas"])
        plan["planner"] = "object"
        if parsed.dryRun {
            plan["dryRun"] = true
            plan["changed"] = true
            return NotesPrivate.shape(plan, isWrite: false)
        }

        // A backup of the attachment rows, before anything changes.
        let title = String((before.first?.text ?? scriptID).prefix(80))
        let action = "notes_edit \(object.op)"
        // Every object edit but an insert changes or removes something that is already in the note.
        var removes = true
        var deletes = false
        switch object {
        case .insertAttachment: removes = false
        case .deleteAttachment: deletes = true
        default: break
        }
        let deletedIdentifier = (plan["attachment"] as? [String: Any])?["identifier"] as? String
        if deletes, deletedIdentifier?.isEmpty != false {
            throw fail(
                "bridge_failed",
                "The NotesShared bridge did not name the attachment to delete, so nothing was changed."
            )
        }
        let saved = try await attachmentGuard.snapshot(
            scriptID: scriptID,
            title: title,
            action: action,
            scriptAttachmentCount: contentAttachmentCount(before)
        )
        if removes, saved == nil {
            throw fail(
                "backup_failed",
                "iMCP+ found no attachment rows for the note in the Notes database to back up, so nothing was changed."
            )
        }
        var extra: [String: Any] = [:]
        if let saved {
            let folder = saved.backup.deletingLastPathComponent()
            extra["attachmentBackup"] = saved.backup.path
            // A table's text is not in the attachment rows: it is saved beside them.
            let table = plan["tableBefore"] ?? plan["tableRows"]
            if let rows = table as? [Any], !(rows.isEmpty) {
                let identifier = (plan["attachment"] as? [String: Any])?["identifier"] as? String ?? "table"
                let file = folder.appendingPathComponent("table-\(identifier).json")
                do {
                    let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.prettyPrinted])
                    try data.write(to: file, options: .atomic)
                    extra["tableBackup"] = file.path
                } catch {
                    throw fail(
                        "backup_failed",
                        "The table's text could not be backed up first (\(error.localizedDescription)), so nothing was changed."
                    )
                }
            }
            if deletes { args["backupFolder"] = folder.path }
        }

        let written = try await bridge(NotesPrivate.Request(action: "edit_object", args: args))
        var out = written
        for (key, value) in extra { out[key] = value }
        out["dryRun"] = false
        out["planner"] = "object"
        out["replicasBefore"] = plan["replicasBefore"]
        out["replicasAfter"] = NotesPrivate.countOrUnknown(written["replicasAfter"])
        out["cloudSync"] = NotesPrivate.cloudSync(from: written["cloudSync"])
        if let saved {
            let removing: Set<String> = deletes ? Set([deletedIdentifier].compactMap { $0 }) : []
            // A mark on an attachment the edit kept is cleared. After a delete nothing is cleared, since clearing
            // works on every attachment of the note and would bring back the deleted one.
            // The repair runs only while `confirm` waits, so the bridge never outlives this call.
            let settled = try await withoutActuallyEscaping(bridge) { bridge in
                let unmark: @Sendable () async throws -> Void = {
                    _ = try await bridge(NotesPrivate.Request(action: "attachments.unmark", args: ["id": scriptID]))
                }
                return try await attachmentGuard.confirm(
                    saved,
                    removing: removing,
                    title: title,
                    action: action,
                    repair: deletes ? nil : unmark
                )
            }
            out["attachmentsVerified"] = settled.warning == nil
            if let warning = settled.warning { out["warning"] = warning }
            if settled.repairs > 0 { out["marksCleared"] = settled.repairs }
        }
        if let current = try? await NotesOrganizeTools.fetchNote(scriptID, runner: runner) {
            out["contentHash"] = current.contentHash
        }
        return NotesPrivate.shape(out, isWrite: true)
    }
}

/// Plans edits with TopoText against a note's stored bytes.
protocol NotesEditing: Sendable {
    /// Applies `edits` to the stored contents of the note, as TopoText's `NoteEditor` does.
    /// - Returns: The edited document, gzip-compressed. Nothing is written anywhere.
    func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data
}

/// What a build without the live Notes reader uses.
struct NotesEditingUnavailable: NotesEditing {
    func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data {
        throw NotesPrivate.Failure(code: "edit_unavailable", message: "This build of iMCP+ cannot plan note edits.")
    }
}
