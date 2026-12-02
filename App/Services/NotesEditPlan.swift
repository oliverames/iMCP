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
    static let maxEdits = 20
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
        var edits: [NoteEdit]
        /// A `set_style` call, which carries no text edits and is done by the bridge itself.
        var restyle: Restyle?
        /// Whether web and mail addresses in the text that the edit adds become links. On unless the call turns it off.
        var linkify = true
    }

    /// The styles that `set_style` and new paragraphs take, with the names Notes' own styles are read back by.
    static let paragraphStyleNames: [String] = [
        "title", "heading", "subheading", "body", "monospaced", "bulleted", "dashed", "numbered", "checklist",
    ]

    /// A call that changes one paragraph's style, and optionally clears its bold, keeping its text.
    struct Restyle: Equatable {
        var paragraph: NoteEdit.ParagraphAnchor
        var style: String
        var clearBold: Bool
    }

    private static func fail(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    static let allowedProperties: Set<String> = ["id", "expectedContentHash", "dryRun", "edits", "linkify"]

    /// The properties that each `op` takes, besides `op`.
    static let opProperties: [String: Set<String>] = [
        "replace_text": ["find", "in_paragraph", "occurrence", "range", "with"],
        "delete_text": ["find", "in_paragraph", "occurrence", "range"],
        "insert_text": ["text", "before", "after", "start_of_paragraph", "end_of_paragraph", "offset"],
        "replace_paragraph": ["paragraph", "with"],
        "delete_paragraph": ["paragraph", "through"],
        "insert_paragraphs": ["paragraphs", "position"],
        "set_checked": ["paragraph", "checked"],
        "set_style": ["paragraph", "style", "clear_bold"],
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
        let isStyle: (Any) -> Bool = { ($0 as? [String: Any])?["op"] as? String == "set_style" }
        if raw.contains(where: isStyle) {
            guard raw.count == 1, let object = raw[0] as? [String: Any] else {
                throw fail(
                    "set_style_alone",
                    "set_style can't be combined with other edits. Make it a call of its own, and make the text edits in another call."
                )
            }
            do {
                return Parsed(
                    id: id,
                    expectedHash: hash,
                    dryRun: dryRun,
                    edits: [],
                    restyle: try restyle(object, budget: &budget),
                    linkify: linkify
                )
            } catch let error as NotesPrivate.Failure { throw fail(error.code, "Edit 0: \(error.message)") }
        }
        let edits = try raw.enumerated().map { index, item -> NoteEdit in
            guard let object = item as? [String: Any] else {
                throw fail("invalid_edits", "Edit \(index) must be an object with an op.")
            }
            do { return try edit(object, budget: &budget) } catch let error as NotesPrivate.Failure {
                throw fail(error.code, "Edit \(index): \(error.message)")
            }
        }
        return Parsed(id: id, expectedHash: hash, dryRun: dryRun, edits: edits, linkify: linkify)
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

    private static func restyle(_ object: [String: Any], budget: inout Budget) throws -> Restyle {
        try NotesPrivate.reject(object, allowed: (opProperties["set_style"] ?? []).union(["op"]))
        let paragraph = try anchor(object, "paragraph", &budget)
        guard let name = object["style"] as? String, paragraphStyleNames.contains(name) else {
            throw fail("invalid_style", "style must be one of: \(paragraphStyleNames.joined(separator: ", ")).")
        }
        let clear = try NotesPrivate.bool(object, "clear_bold") ?? false
        return Restyle(paragraph: paragraph, style: name, clearBold: clear)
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
            if let name = value["style"] {
                guard let name = name as? String, let found = styles[name] else {
                    throw fail("invalid_style", "style must be one of: body, bulleted, numbered, checklist.")
                }
                style = found
            }
            let checked = try NotesPrivate.bool(value, "checked") ?? false
            if checked, style != .checklist {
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
        /// state, links, and attachments. Equal text and equal key mean that Notes needs no change there.
        var key: String
        var style: String
        var checked: Bool?
        var links: Int

        init(text: String, key: String, style: String = "body", checked: Bool? = nil, links: Int = 0) {
            self.text = text
            self.key = key
            self.style = style
            self.checked = checked
            self.links = links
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
                links: (object["links"] as? NSNumber)?.intValue ?? 0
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
    static func plan(before given: [Paragraph], after edited: [Paragraph]) throws -> Plan {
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
            // The note's empty last paragraph, which the edited document fills with paragraphs added at the end of the
            // note: the edited document has no empty paragraph after them. The tail has no line feed to replace and
            // nothing after it, so those paragraphs, whatever their number or style, go in where it was.
            let tailTaken =
                i == before.count && before.count > 1 && before[i - 1].text.isEmpty
                && removed.contains(i - 1) && j == after.count && j - firstNew >= i - firstOld
            let paired = tailTaken ? i - firstOld - 1 : min(i - firstOld, j - firstNew)
            for k in 0 ..< paired {
                let (b, a) = (firstOld + k, firstNew + k)
                guard !identical(before[b], after[a]) else { continue }
                hunks.append(contentsOf: try pairHunks(b, a, before: before, after: after, old: old, new: new))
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
        return settled
    }

    /// The ranges that turn paragraph `b` of the note into paragraph `a` of the edited note.
    private static func pairHunks(
        _ b: Int,
        _ a: Int,
        before: [Paragraph],
        after: [Paragraph],
        old: Layout,
        new: Layout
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
                        "The edit changes the style of an empty last paragraph, which can't be written in place."
                    )
                }
                length += 1
                afterLength += 1
            }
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
                    "The edit would replace text that holds an attachment, a tag, or a link card. Nothing was written. Edit the text around it."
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
        editor: any NotesEditing
    ) async throws -> [String: Any] {
        let parsed = try parse(arguments)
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
        if let restyle = parsed.restyle {
            return try await runRestyle(
                restyle,
                parsed: parsed,
                scriptID: scriptID,
                before: before,
                snapshot: snapshot,
                dataDigest: dataDigest,
                held: held,
                defaults: defaults,
                bridge: bridge,
                runner: runner
            )
        }

        let edited: Data
        do { edited = try await editor.edit(data, noteIdentifier: identifier, applying: parsed.edits) } catch {
            throw failure(error)
        }
        let decoded = try await bridge(
            NotesPrivate.Request(action: "edit_decode", args: ["dataBase64": edited.base64EncodedString()])
        )
        let after = settledTail(before: before, after: try paragraphs(from: decoded["paragraphs"]))
        let plan = try plan(before: before, after: after)
        let shownPreview = preview(
            id: scriptID,
            before: before,
            after: after,
            plan: plan,
            baseContentHash: parsed.expectedHash,
            dryRun: parsed.dryRun
        )
        var shown = shownPreview
        shown["replicasBefore"] = NotesPrivate.countOrUnknown(snapshot["replicas"])
        if parsed.dryRun { return shown }
        if plan.hunks.isEmpty {
            return NotesPrivate.shape(shown.merging(["verified": true]) { _, new in new }, isWrite: true)
        }

        var args: [String: Any] = [
            "id": parsed.id,
            "dataBase64": edited.base64EncodedString(),
            "baseDataSHA256": dataDigest,
            "beforeTextSHA256": textHash(before),
            "afterTextSHA256": textHash(after),
            "hunks": plan.hunks.map {
                [
                    "location": $0.location, "length": $0.length, "afterLocation": $0.afterLocation,
                    "afterLength": $0.afterLength,
                ]
            },
            "after": after.map { ["text": $0.text, "key": $0.key] },
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString,
            "linkify": parsed.linkify,
        ]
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

extension NotesEdit {
    /// The paragraph a `set_style` names, as an index into `before`, which must hold no attachment.
    static func restyleTarget(_ restyle: Restyle, in before: [Paragraph]) throws -> Int {
        let counted = counted(before)
        let index: Int
        switch restyle.paragraph {
        case .index(let given):
            guard counted.indices.contains(given) else {
                throw fail(
                    "paragraph_not_found",
                    "The note has \(counted.count) paragraphs; paragraph indexes start at 0."
                )
            }
            index = given
        case .containing(let text):
            let hits = counted.indices.filter { counted[$0].text.contains(text) }
            guard let first = hits.first else {
                throw fail("paragraph_not_found", "No paragraph contains that text.")
            }
            guard hits.count == 1 else {
                throw fail("ambiguous_paragraph", "More than one paragraph contains that text. Use its index.")
            }
            index = first
        }
        // Notes takes a note's name from its first paragraph, so only that one is given the Title style.
        // Whether Notes keeps a Title paragraph further down is not something this checked, so it is refused.
        if restyle.style == "title", index != 0 {
            throw fail(
                "title_not_first",
                "Only the first paragraph of a note can be given the title style, because Notes takes the note's name from it. Use heading or subheading for another paragraph."
            )
        }
        if counted[index].text.contains("\u{FFFC}") {
            throw fail(
                "edit_would_touch_attachment",
                "That paragraph holds an attachment, a tag, or a link card, so its style isn't changed. Nothing was written."
            )
        }
        return index
    }

    /// A `set_style` call: checks the paragraph, and has the bridge change it, all or nothing.
    fileprivate static func runRestyle(
        _ restyle: Restyle,
        parsed: Parsed,
        scriptID: String,
        before: [Paragraph],
        snapshot: [String: Any],
        dataDigest: String,
        held: NotesPrivate.Request,
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning
    ) async throws -> [String: Any] {
        let index = try restyleTarget(restyle, in: before)
        let paragraph = before[index]
        var shown: [String: Any] = [
            "id": scriptID,
            "dryRun": parsed.dryRun,
            "baseContentHash": parsed.expectedHash,
            "paragraph": index,
            "text": clip(paragraph.text, previewParagraphTextLimit),
            "styleBefore": paragraph.style,
            "styleAfter": restyle.style,
            "clearBold": restyle.clearBold,
            "changed": paragraph.style != restyle.style || restyle.clearBold,
            "replicasBefore": NotesPrivate.countOrUnknown(snapshot["replicas"]),
        ]
        if parsed.dryRun { return shown }
        guard shown["changed"] as? Bool == true else {
            shown["verified"] = true
            return NotesPrivate.shape(shown, isWrite: true)
        }
        let args: [String: Any] = [
            "id": parsed.id,
            "paragraph": index,
            "expectedText": paragraph.text,
            "style": restyle.style,
            "clearBold": restyle.clearBold,
            "baseDataSHA256": dataDigest,
            "beforeTextSHA256": textHash(before),
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString,
            "expectedRevisions": held.args["expectedRevisions"] as Any,
        ]
        let written = try await bridge(NotesPrivate.Request(action: "edit_restyle", args: args))
        var out = shown
        for (key, value) in written { out[key] = value }
        out["dryRun"] = false
        out["replicasAfter"] = NotesPrivate.countOrUnknown(written["replicasAfter"])
        out["cloudSync"] = NotesPrivate.cloudSync(from: written["cloudSync"])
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
        throw NotesPrivate.Failure(code: "edit_unavailable", message: "This build of iMCP cannot plan note edits.")
    }
}
