import CryptoKit
import Foundation
import TopoText

/// Plans `notes_edit` text edits on the paragraphs themselves, with no help from TopoText.
///
/// TopoText plans an edit on the note's stored bytes and, to be safe, refuses a few things that are safe to write
/// when the paragraph's attachments are known: any added text in a paragraph that holds an attachment whose stored
/// run carries no type (an inline image beside text or an emoji), and text that carries U+FFFC. This planner works on
/// the paragraph list that the bridge reads from the live note, where every attachment's type is known, and gives the
/// same answers for the edits that both can plan. It runs only when TopoText refuses one of those things, or when
/// the call needs something TopoText has no name for (paragraph styles such as heading).
///
/// What it returns is an edited paragraph list in which unchanged paragraphs keep their key. `NotesEdit.plan`
/// turns the difference into range edits, and `segments` says where the text that each range puts in takes its
/// attributes from, because there is no edited document to cut them from.
///
/// An attachment (U+FFFC) is never created, moved to another paragraph or removed here: an edit may replace or
/// move text around one, and a replaced range that holds attachments must be replaced by text with as many.
enum NativeNotesEdit {
    static let tableType = "com.apple.notes.table"

    enum Origin: Equatable, Sendable {
        case existing
        case new(NotesEdit.ParagraphSpec)
    }

    struct Result {
        var after: [NotesEdit.Paragraph]
        var origins: [Origin]
        /// `set_checked` edits, as formats on the edited paragraphs (they change an attribute, not text).
        var formats: [NotesEdit.Format]
    }

    /// Where the attributes of the text that one range puts in come from.
    struct Segment: Equatable, Sendable {
        var length: Int
        /// An index into the note's text whose attributes the text takes (its link kept only inside a link and its
        /// attachment never), or nil for text that takes none.
        var source: Int?
        /// For a new paragraph: its style, which is all it takes.
        var style: String?
        var checked: Bool?
    }

    /// The key of the empty last paragraph, which has no character to carry a style: Notes' default style, "s3i0".
    static let tailKey: String = {
        let digest = SHA256.hash(data: Data("s3i0".utf8)).map { String(format: "%02x", $0) }.joined()
        return String(digest.prefix(16))
    }()

    private static func fail(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    private struct Line {
        var units: [UInt16]
        var key: String
        var fine: String
        var style: String
        var checked: Bool?
        var links: Int
        var types: [String]
        var origin: Origin
        var edited = false
        var id: Int
    }

    private struct State {
        var lines: [Line]
        var tail: Bool
        var nextID: Int
        var checks: [(id: Int, checked: Bool)] = []

        var counted: Int { lines.count - (tail ? 1 : 0) }

        func flat() -> [UInt16] {
            var out: [UInt16] = []
            for (index, line) in lines.enumerated() {
                if index > 0 { out.append(0x0A) }
                out.append(contentsOf: line.units)
            }
            return out
        }

        /// The offset in the note's text where line `index` starts.
        func start(_ index: Int) -> Int {
            var offset = 0
            for line in lines[..<index] { offset += line.units.count + 1 }
            return offset
        }

        func paragraph(_ anchor: NoteEdit.ParagraphAnchor) throws -> Int {
            switch anchor {
            case .index(let index):
                guard index >= 0, index < counted else {
                    throw NativeNotesEdit.fail(
                        "paragraph_not_found",
                        "The note has \(counted) paragraphs at that point; paragraph indexes start at 0 and count as each edit leaves the note."
                    )
                }
                return index
            case .containing(let text):
                let needle = text as NSString
                let hits = (0 ..< counted).filter {
                    needle.length > 0
                        && (String(decoding: lines[$0].units, as: UTF16.self) as NSString).range(of: text).location
                            != NSNotFound
                }
                guard let first = hits.first else {
                    throw NativeNotesEdit.fail("paragraph_not_found", "No paragraph contains that text.")
                }
                guard hits.count == 1 else {
                    throw NativeNotesEdit.fail(
                        "ambiguous_paragraph",
                        "More than one paragraph contains that text. Use its index."
                    )
                }
                return first
            }
        }

        /// The ranges where text occurs in a range of the note, from first to last (matches can overlap).
        func occurrences(of text: String, in scope: Range<Int>) -> [Range<Int>] {
            guard !text.isEmpty else { return [] }
            let string = String(decoding: flat(), as: UTF16.self) as NSString
            var found: [Range<Int>] = []
            var begin = scope.lowerBound
            while begin < scope.upperBound {
                let match = string.range(
                    of: text,
                    options: [],
                    range: NSRange(location: begin, length: scope.upperBound - begin)
                )
                guard match.location != NSNotFound, match.length > 0 else { break }
                found.append(match.location ..< match.location + match.length)
                let first = string.character(at: match.location)
                let pair =
                    UTF16.isLeadSurrogate(first) && match.length > 1
                    && UTF16.isTrailSurrogate(string.character(at: match.location + 1))
                begin = match.location + (pair ? 2 : 1)
            }
            return found
        }

        func content(_ index: Int) -> Range<Int> {
            let begin = start(index)
            return begin ..< begin + lines[index].units.count
        }

        func range(of match: NoteEdit.TextMatch) throws -> Range<Int> {
            let scope = try match.paragraph.map { content(try paragraph($0)) } ?? 0 ..< flat().count
            let found = occurrences(of: match.text, in: scope)
            guard !found.isEmpty else {
                throw NativeNotesEdit.fail("text_not_found", "That text was not found.")
            }
            if let occurrence = match.occurrence {
                guard occurrence >= 1, occurrence <= found.count else {
                    throw NativeNotesEdit.fail(
                        "occurrence_not_found",
                        "The text has \(found.count) matches, so there is no occurrence \(occurrence)."
                    )
                }
                return found[occurrence - 1]
            }
            guard found.count == 1 else {
                throw NativeNotesEdit.fail(
                    "ambiguous_text",
                    "The text matches \(found.count) times. Say which one with occurrence, or narrow it with in_paragraph."
                )
            }
            return found[0]
        }

        func range(of selection: NoteEdit.TextSelection) throws -> Range<Int> {
            switch selection {
            case .match(let match): return try range(of: match)
            case .paragraphText(let anchor): return content(try paragraph(anchor))
            case .range(let range): return range
            }
        }

        func offset(of position: NoteEdit.TextPosition) throws -> Int {
            switch position {
            case .before(let match): return try range(of: match).lowerBound
            case .after(let match): return try range(of: match).upperBound
            case .startOfParagraph(let anchor): return content(try paragraph(anchor)).lowerBound
            case .endOfParagraph(let anchor): return content(try paragraph(anchor)).upperBound
            case .offset(let offset): return offset
            }
        }

        /// Replaces a range of one paragraph's text with text of one line.
        mutating func replace(_ range: Range<Int>, with inserted: [UInt16]) throws {
            let units = flat()
            guard range.lowerBound >= 0, range.upperBound <= units.count else {
                throw NativeNotesEdit.fail("invalid_position", "That position is outside the note's text.")
            }
            for boundary in [range.lowerBound, range.upperBound] where boundary > 0 && boundary < units.count {
                if UTF16.isLeadSurrogate(units[boundary - 1]), UTF16.isTrailSurrogate(units[boundary]) {
                    throw NativeNotesEdit.fail("invalid_position", "That position is inside one character.")
                }
            }
            guard !inserted.contains(where: { $0 == 0x0A || $0 == 0x0D }) else {
                throw NativeNotesEdit.fail(
                    "use_insert_paragraphs",
                    "New text is one line. Use insert_paragraphs to add paragraphs."
                )
            }
            let removed = Array(units[range])
            guard removed != inserted else { return }
            guard !removed.contains(0x0A) else {
                throw NativeNotesEdit.fail(
                    "edit_joins_paragraphs",
                    "That range joins two paragraphs. Delete whole paragraphs with delete_paragraph, or edit each paragraph separately."
                )
            }
            let gone = removed.filter { $0 == 0xFFFC }.count, added = inserted.filter { $0 == 0xFFFC }.count
            guard gone == added else {
                throw NativeNotesEdit.fail(
                    gone > added ? "edit_would_delete_attachment" : "invalid_arguments",
                    gone > added
                        ? "That range holds \(gone) attachment(s) (U+FFFC) and the new text holds \(added). An attachment is never removed: narrow the range to the text beside it, or keep each U+FFFC in the new text."
                        : "The new text carries \(added) U+FFFC mark(s) for an attachment but the range it replaces holds \(gone). An attachment is never added by an edit."
                )
            }
            var index = 0, begin = 0
            while index < lines.count - 1, range.lowerBound > begin + lines[index].units.count {
                begin += lines[index].units.count + 1
                index += 1
            }
            if !inserted.isEmpty, lines[index].types.contains(NativeNotesEdit.tableType) {
                throw NativeNotesEdit.fail(
                    "edit_touches_table_or_attachment",
                    "That paragraph holds a table, and text can't share a paragraph with a table."
                )
            }
            let within = range.lowerBound - begin
            lines[index].units.replaceSubrange(within ..< within + removed.count, with: inserted)
            lines[index].edited = true
        }

        mutating func insert(
            _ pieces: [(units: [UInt16], spec: NotesEdit.ParagraphSpec)],
            at position: NoteEdit.ParagraphPosition
        ) throws {
            guard !pieces.isEmpty else { return }
            if pieces.contains(where: { $0.units.contains(0xFFFC) }) {
                throw NativeNotesEdit.fail(
                    "invalid_arguments",
                    "New paragraphs can't carry U+FFFC: an edit never adds an attachment."
                )
            }
            var at: Int
            switch position {
            case .end: at = counted
            case .before(let anchor): at = try paragraph(anchor)
            case .after(let anchor): at = try paragraph(anchor) + 1
            }
            for (number, piece) in pieces.enumerated() where piece.spec.style == "title" {
                // Notes names the note from its first paragraph, so only the paragraph that lands first can be the title.
                guard number == 0, at == 0 else {
                    throw NativeNotesEdit.fail(
                        "title_not_first",
                        "A new paragraph can have the title style only where it becomes the first paragraph of the note (position before paragraph 0). Use heading or subheading here, or set_style on paragraph 0."
                    )
                }
            }
            let made = pieces.map { piece -> Line in
                defer { nextID += 1 }
                let key = "new:\(piece.spec.style):\(piece.spec.checked)"
                return Line(
                    units: piece.units,
                    key: key,
                    fine: key,
                    style: piece.spec.style,
                    checked: piece.spec.style == "checklist" ? piece.spec.checked : nil,
                    links: 0,
                    types: [],
                    origin: .new(piece.spec),
                    id: nextID
                )
            }
            if at >= counted {
                // The end: the empty last paragraph, if the note has one, is where the new paragraphs go, and the
                // last of them has no line feed unless it is empty (then the note ends in an empty paragraph again).
                if tail { lines.removeLast() }
                if lines.count == 1, lines[0].units.isEmpty, !tail { lines.removeAll() }
                lines.append(contentsOf: made)
                tail = false
                if pieces.last?.units.isEmpty == true {
                    lines.append(Self.makeTail(id: nextID))
                    nextID += 1
                    tail = true
                }
            } else {
                lines.insert(contentsOf: made, at: at)
            }
        }

        static func makeTail(id: Int) -> Line {
            Line(
                units: [],
                key: NativeNotesEdit.tailKey,
                fine: NativeNotesEdit.tailKey,
                style: "body",
                checked: nil,
                links: 0,
                types: [],
                origin: .existing,
                id: id
            )
        }

        mutating func delete(
            _ first: NoteEdit.ParagraphAnchor,
            through last: NoteEdit.ParagraphAnchor?,
            keepingAttachments keep: Bool
        ) throws {
            var lower = try paragraph(first)
            var upper = try last.map { try paragraph($0) } ?? lower
            if upper < lower { swap(&lower, &upper) }
            if lines[lower ... upper].contains(where: { $0.units.contains(0xFFFC) }) {
                guard keep else {
                    throw NativeNotesEdit.fail(
                        "edit_would_delete_attachment",
                        "A paragraph in that range holds an attachment (U+FFFC), and an attachment is never removed. Pass keep_attachments: true to delete everything else in the range and keep those paragraphs, or leave that paragraph out of the range."
                    )
                }
                for index in (lower ... upper).reversed() where !lines[index].units.contains(0xFFFC) {
                    lines.remove(at: index)
                }
                return
            }
            let reachesEnd = upper == counted - 1
            let previousEmpty = lower > 0 && lines[lower - 1].units.isEmpty
            lines.removeSubrange(lower ... upper)
            if lines.isEmpty {
                lines = [Self.makeTail(id: nextID)]
                nextID += 1
                tail = false
            } else if reachesEnd, !tail, previousEmpty {
                // An empty paragraph before the deleted ones keeps its line feed, so the note ends in an empty paragraph.
                lines.append(Self.makeTail(id: nextID))
                nextID += 1
                tail = true
            }
        }
    }

    static func apply(
        _ edits: [NoteEdit],
        paragraphStyles: [Int: [NotesEdit.ParagraphSpec]],
        keepingAttachments: Set<Int> = [],
        to before: [NotesEdit.Paragraph]
    ) throws -> Result {
        var state = State(
            lines: before.enumerated().map { index, paragraph in
                Line(
                    units: Array(paragraph.text.utf16),
                    key: paragraph.key,
                    fine: paragraph.fine,
                    style: paragraph.style,
                    checked: paragraph.checked,
                    links: paragraph.links,
                    types: paragraph.attachmentTypes,
                    origin: .existing,
                    id: index
                )
            },
            tail: before.count > 1 && before.last?.text.isEmpty == true,
            nextID: before.count
        )
        for (index, edit) in edits.enumerated() {
            switch edit {
            case .replaceText(let selection, let text):
                try state.replace(try state.range(of: selection), with: Array(text.utf16))
            case .deleteText(let selection):
                try state.replace(try state.range(of: selection), with: [])
            case .insertText(let text, let position):
                let offset = try state.offset(of: position)
                try state.replace(offset ..< offset, with: Array(text.utf16))
            case .deleteParagraphs(let first, let last):
                try state.delete(first, through: last, keepingAttachments: keepingAttachments.contains(index))
            case .insertParagraphs(let paragraphs, let position):
                let specs = paragraphStyles[index]
                var pieces: [(units: [UInt16], spec: NotesEdit.ParagraphSpec)] = []
                for (number, paragraph) in paragraphs.enumerated() {
                    let spec =
                        specs?[number]
                        ?? NotesEdit.ParagraphSpec(style: styleName(paragraph.style), checked: paragraph.isChecked)
                    let lines = paragraph.text.replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                        .split(separator: "\n", omittingEmptySubsequences: false)
                    for line in lines { pieces.append((Array(line.utf16), spec)) }
                }
                try state.insert(pieces, at: position)
            case .setChecked(let checked, let anchor):
                let line = try state.paragraph(anchor)
                guard state.lines[line].style == "checklist" else {
                    throw fail("not_checklist_item", "That paragraph is not a checklist item.")
                }
                if state.lines[line].checked != checked {
                    state.lines[line].checked = checked
                    state.checks.append((state.lines[line].id, checked))
                }
            @unknown default:
                throw fail("edit_unavailable", "This edit is not one that the native planner knows.")
            }
        }
        var after: [NotesEdit.Paragraph] = []
        var origins: [Origin] = []
        for line in state.lines {
            var paragraph = NotesEdit.Paragraph(
                text: String(decoding: line.units, as: UTF16.self),
                key: line.key,
                style: line.style,
                checked: line.checked,
                links: line.links,
                fine: line.edited ? "" : line.fine,
                attachmentTypes: line.types
            )
            // A checklist item's state is changed as a format, so the key a paragraph is compared by stays as it was.
            if let check = state.checks.last(where: { $0.id == line.id }) { paragraph.checked = check.checked }
            after.append(paragraph)
            origins.append(line.origin)
        }
        var formats: [NotesEdit.Format] = []
        for check in state.checks {
            guard let index = state.lines.firstIndex(where: { $0.id == check.id }),
                index < state.counted
                    || state.lines.count == 1
            else { continue }
            if let existing = formats.firstIndex(where: { $0.paragraph == .index(index) }) {
                formats[existing].checked = check.checked
            } else {
                var format = NotesEdit.Format(paragraph: .index(index))
                format.checked = check.checked
                formats.append(format)
            }
        }
        return Result(after: after, origins: origins, formats: formats)
    }

    private static func styleName(_ style: NoteEdit.NewParagraph.Style) -> String {
        switch style {
        case .body: return "body"
        case .bulleted: return "bulleted"
        case .numbered: return "numbered"
        case .checklist: return "checklist"
        @unknown default: return "body"
        }
    }

    // MARK: - Where the replacement text takes its attributes from

    /// The pieces of the text that `hunk` puts in, and where each takes its attributes from.
    ///
    /// New paragraphs (text and line feed) take only their paragraph style. Text inside an existing paragraph takes
    /// the attributes of the text it replaces, or, when it replaces nothing, of the character before it in the
    /// paragraph, or of the one after it at the start of a paragraph (the rule TopoText's editor follows).
    static func segments(
        for hunk: NotesEdit.Hunk,
        before: [NotesEdit.Paragraph],
        after: [NotesEdit.Paragraph],
        origins: [Origin]
    ) -> [Segment] {
        guard hunk.afterLength > 0 else { return [] }
        let old = Array(before.map(\.text).joined(separator: "\n").utf16)
        var source: Int?
        if hunk.length > 0 {
            source = hunk.location
        } else if hunk.location > 0, old[hunk.location - 1] != 0x0A {
            source = hunk.location - 1
        } else if hunk.location < old.count {
            source = hunk.location
        }
        var out: [Segment] = []
        var begin = 0
        let low = hunk.afterLocation, high = low + hunk.afterLength
        for (index, paragraph) in after.enumerated() {
            let length = paragraph.text.utf16.count
            let end = begin + length + (index < after.count - 1 ? 1 : 0)
            defer { begin = end }
            let from = max(low, begin), to = min(high, end)
            guard from < to else { continue }
            var segment = Segment(length: to - from, source: source)
            if index < origins.count, case .new(let spec) = origins[index] {
                segment = Segment(
                    length: to - from,
                    source: nil,
                    style: spec.style,
                    checked: spec.style == "checklist" ? spec.checked : nil
                )
            }
            if let last = out.last, last.source == segment.source, last.style == segment.style,
                last.checked == segment.checked
            {
                out[out.count - 1].length += segment.length
            } else {
                out.append(segment)
            }
        }
        return out
    }
}
