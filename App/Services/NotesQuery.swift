import CryptoKit
import Foundation
import TopoText

// This file holds the parts of the Notes service that don't need a database:
// what a note's contents hold, the filters built on that, and the output shapes.
// TopoText builds notes and folders only from a database,
// so these functions take their plain values (`Note.Content`, a folder's name and parent) instead.

/// Something that a note's contents can hold, for the `has` filter of `notes_fetch`.
enum NoteFeature: String, CaseIterable, Sendable {
    /// Any object other than a tag, mention, note link, or calculation result:
    /// an image, a table, a drawing, a file, or a link card.
    case attachment
    case checklist
    case table
    /// A link in the text or a link card for a web page.
    case link
    case drawing
    case image
    case pdf
    case audio
    case video
    /// A scanned document.
    case scan
}

/// What a note's contents hold, found by reading its paragraphs once.
struct NoteTraits: Sendable, Hashable {
    /// The tags in the note, as `#name` in the order they first appear, without repeats.
    var tags: [String] = []
    var features: Set<NoteFeature> = []
    var wordCount = 0
    /// The web addresses in the note's text and link cards, without repeats.
    var links: [String] = []

    init(content: TopoText.Note.Content) {
        var seenTags: Set<String> = []
        var seenLinks: Set<String> = []
        for paragraph in content.paragraphs {
            if paragraph.style.kind == .checklist {
                features.insert(.checklist)
            }
            var text = ""
            for run in paragraph.runs {
                if let link = run.link, seenLinks.insert(link).inserted {
                    links.append(link)
                    features.insert(.link)
                }
                guard let attachment = run.attachment else {
                    text += run.text
                    continue
                }
                // The run's text is the object replacement character, which is not a word.
                text += " "
                record(attachment, tags: &seenTags, links: &seenLinks)
            }
            wordCount += text.split(whereSeparator: \.isWhitespace).count
        }
    }

    private mutating func record(
        _ attachment: TopoText.Note.Attachment,
        tags seenTags: inout Set<String>,
        links seenLinks: inout Set<String>
    ) {
        let kind = attachment.kind
        if !kind.isInline {
            features.insert(.attachment)
        }
        switch kind {
        case .hashtag:
            if let tag = attachment.displayText.flatMap(NoteFilter.normalizedTag),
                seenTags.insert(tag.lowercased()).inserted
            {
                tags.append("#" + tag)
            }
        case .table: features.insert(.table)
        case .webLink:
            features.insert(.link)
            if let url = attachment.url?.absoluteString, seenLinks.insert(url).inserted {
                links.append(url)
            }
        case .drawing: features.insert(.drawing)
        case .image: features.insert(.image)
        case .pdf: features.insert(.pdf)
        case .audio: features.insert(.audio)
        case .video: features.insert(.video)
        case .scannedDocument: features.insert(.scan)
        case .mention, .noteLink, .calculation, .inlineText, .contact, .file: break
        }
    }
}

/// Filters for notes that Notes can't apply itself,
/// because they depend on what a note holds or on flags that `FetchRequest` has no field for.
///
/// Like the fields of `FetchRequest`, the filters combine with AND.
struct NoteFilter: Sendable, Equatable {
    /// Tags that every result must have, without the leading `#`.
    var tags: [String] = []
    var features: Set<NoteFeature> = []
    var isPinned: Bool?
    var isLocked: Bool?
    var minimumWords: Int?
    var maximumWords: Int?
    var createdStart: Date?
    var createdEnd: Date?
    var isShared: Bool?
    /// The uppercased UUIDs of the shared notes, which `isShared` is compared with. TopoText doesn't
    /// read sharing, so `NotesIDTable.sharedNoteUUIDs` supplies them when `isShared` is set.
    var sharedNoteIDs: Set<String> = []
    var isQuickNote: Bool?
    /// The uppercased UUIDs of the Quick Notes (`ZISSYSTEMPAPER = 1`), which `isQuickNote` is compared with.
    /// TopoText doesn't expose the flag, so `NotesIDTable.quickNoteUUIDs` supplies them when `isQuickNote` is set.
    var quickNoteIDs: Set<String> = []

    /// Whether a note's contents have to be read to apply the filter.
    /// Tags come from the database's tag records, so a tag filter does not
    /// need the note's text.
    var needsContents: Bool {
        !features.isEmpty || minimumWords != nil || maximumWords != nil
    }

    /// Whether the filter reads the database's tag records.
    var needsTags: Bool { !tags.isEmpty }

    var isEmpty: Bool {
        !needsContents && !needsTags && isPinned == nil && isLocked == nil
            && createdStart == nil && createdEnd == nil && isShared == nil && isQuickNote == nil
    }

    /// Whether the note passes the shared filter.
    func matches(sharingOf id: TopoText.Note.ID) -> Bool {
        guard let isShared else { return true }
        return sharedNoteIDs.contains(id.description.uppercased()) == isShared
    }

    /// Whether the note passes the Quick Note filter.
    func matches(quickNoteOf id: TopoText.Note.ID) -> Bool {
        guard let isQuickNote else { return true }
        return quickNoteIDs.contains(id.description.uppercased()) == isQuickNote
    }

    /// Returns a tag as Notes compares it: without `#` or surrounding white space.
    /// - Returns: `nil` if nothing remains.
    static func normalizedTag(_ tag: String) -> String? {
        var tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while tag.hasPrefix("#") {
            tag.removeFirst()
        }
        return tag.isEmpty ? nil : tag
    }

    /// Whether a note's flags and dates pass the filter, before its contents are read.
    func matches(isPinned: Bool, isLocked: Bool, creationDate: Date?) -> Bool {
        if let wanted = self.isPinned, wanted != isPinned { return false }
        if let wanted = self.isLocked, wanted != isLocked { return false }
        // A note without a creation date can't be placed in a range.
        if createdStart != nil || createdEnd != nil {
            guard let creationDate else { return false }
            if let createdStart, creationDate < createdStart { return false }
            if let createdEnd, creationDate >= createdEnd { return false }
        }
        return true
    }

    /// Whether the note's tag records pass the tag filter.
    ///
    /// The records are the same ones the note's `keywords` come from, so a
    /// tag filter matches what the output shows.
    func matches(tags: [TopoText.Note.Tag]) -> Bool {
        guard !self.tags.isEmpty else { return true }
        let present = Set(
            tags.map(\.text).compactMap(Self.normalizedTag).map { $0.lowercased() }
        )
        return self.tags.allSatisfy { tag in
            Self.normalizedTag(tag).map { present.contains($0.lowercased()) } ?? false
        }
    }

    /// Whether a note's contents pass the content filters.
    func matches(_ traits: NoteTraits) -> Bool {
        if !features.isSubset(of: traits.features) { return false }
        if let minimumWords, traits.wordCount < minimumWords { return false }
        if let maximumWords, traits.wordCount > maximumWords { return false }
        return true
    }
}

// MARK: - Output

extension TopoText.Note.Attachment.Kind {
    /// The name of the kind in tool output.
    var label: String {
        switch self {
        case .hashtag: return "tag"
        case .mention: return "mention"
        case .noteLink: return "noteLink"
        case .calculation: return "calculation"
        case .inlineText: return "inlineText"
        case .table: return "table"
        case .webLink: return "webLink"
        case .drawing: return "drawing"
        case .scannedDocument: return "scannedDocument"
        case .image: return "image"
        case .pdf: return "pdf"
        case .audio: return "audio"
        case .video: return "video"
        case .contact: return "contact"
        case .file: return "file"
        }
    }
}

extension NoteTraits {
    /// The traits as properties of a note in tool output.
    ///
    /// Tags are not here: a note's `keywords` come from the database's tag
    /// records, which are the same records the tag filter reads.
    var properties: [String: Value] {
        var object: [String: Value] = ["wordCount": .int(wordCount)]
        if !features.isEmpty {
            object["has"] = .array(features.map(\.rawValue).sorted().map { .string($0) })
        }
        if !links.isEmpty {
            object["links"] = .array(links.map { .string($0) })
        }
        return object
    }
}

/// The link that opens a note in the Notes app.
func noteURL(for id: TopoText.Note.ID) -> String {
    "notes://showNote?identifier=\(id.description)"
}

/// The `notes_deep_link` result: the `applenotes://` link that opens the note, as the engine's
/// `notes_open_link` returns it, with the note's identifier and title.
func noteDeepLinkValue(identifier: String, title: String) -> Value {
    .object([
        "deepLink": .string("applenotes://showNote?identifier=\(identifier)"),
        "identifier": .string(identifier),
        "name": .string(title.isEmpty ? "New Note" : title),
    ])
}

/// Attachments of a note for `notes_attachments`, together with whether recognized or handwriting text
/// hit the whole-result limit.
struct AttachmentList: Sendable {
    var values: [Value]
    /// `true` when the whole-result recognized-text limit cut or left out text from one or more attachments.
    var recognizedTextTruncated: Bool
}

/// The attachments of a note, as objects of the note's `hasPart` property,
/// with what Notes records about each attachment but not the file's contents.
///
/// Tags, mentions, links to notes, and calculation results are text within a line
/// and are left out; a tag is in the note's `keywords`.
/// - Parameters:
///   - content: The contents of the note.
///   - fileSize: Returns the size in bytes of the file that holds an attachment, or `nil` if it has none.
func attachmentValues(
    in content: TopoText.Note.Content,
    recognizedTextLimit: Int = recognizedTextLimit,
    recognizedTextTotalLimit: Int = recognizedTextTotalLimit,
    fileSize: (TopoText.Note.Attachment) -> Int?
) -> AttachmentList {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var values: [Value] = []
    var budget = RecognizedTextBudget(
        remaining: recognizedTextTotalLimit,
        perAttachmentLimit: recognizedTextLimit
    )
    for paragraph in content.paragraphs {
        for attachment in paragraph.runs.compactMap(\.attachment) {
            let kind = attachment.kind
            guard !kind.isInline, seen.insert(attachment.id).inserted else { continue }
            var object: [String: Value] = [
                "@id": .string(attachment.id.description),
                "@type": "MediaObject",
                "kind": .string(kind.label),
            ]
            if let name = attachment.fileName ?? attachment.title {
                object["name"] = .string(name)
            }
            if let type = attachment.typeIdentifier {
                object["encodingFormat"] = .string(type)
            }
            if let url = attachment.url {
                object["url"] = .string(url.absoluteString)
            }
            if kind == .webLink, let summary = attachment.summary, !summary.isEmpty {
                object["description"] = .string(summary)
            }
            if let size = fileSize(attachment) {
                object["contentSize"] = .int(size)
            }
            object.merge(budget.properties(of: attachment)) { current, _ in current }
            values.append(.object(object))
        }
    }
    return AttachmentList(values: values, recognizedTextTruncated: budget.truncated)
}

/// Splits an attachment list into the attachments that Notes keeps and a count of those it has marked for deletion.
///
/// - Parameter markedIDs: the UUIDs (`@id`) of the note's attachments that are marked, in upper case.
func withoutMarkedAttachments(_ values: [Value], markedIDs: Set<String>) -> (kept: [Value], omitted: Int) {
    guard !markedIDs.isEmpty else { return (values, 0) }
    let kept = values.filter { value in
        guard let id = value.objectValue?["@id"]?.stringValue else { return true }
        return !markedIDs.contains(id.uppercased())
    }
    return (kept, values.count - kept.count)
}

/// The most characters of recognized or handwriting text that a tool result carries for one attachment.
let recognizedTextLimit = 4_000

/// The most characters of recognized and handwriting text that a single tool result carries across all attachments.
let recognizedTextTotalLimit = 16_000

/// The text that Notes recognized in an image or scan, labeled as such, or nothing if there is none.
///
/// This is not note text: Notes finds it by reading the picture, so it can be wrong or incomplete.
/// Observed in real macOS Notes stores (`ZOCRSUMMARY`): Notes follows each recognized line with
/// alternate readings of that line indented by a tab; only the first reading is kept.
/// A long text is cut at `limit` characters and flagged with `recognizedTextTruncated`.
func recognizedTextProperties(
    of attachment: TopoText.Note.Attachment,
    limit: Int = recognizedTextLimit
) -> [String: Value] {
    labeledReadings(attachment.recognizedText, key: "recognizedText", limit: limit)
}

/// The text that Notes recognized in handwriting in a drawing, labeled as such, or nothing if there is none.
///
/// Like `recognizedTextProperties(of:limit:)`, this is not note text and can be wrong or incomplete;
/// it is trimmed, cut at `limit` characters, and flagged with `handwritingTextTruncated`.
/// `firstReadings(of:)` leaves text without tab-indented alternate readings unchanged,
/// so it is applied here too even though tab-indented lines were only observed in `ZOCRSUMMARY`.
func handwritingTextProperties(
    of attachment: TopoText.Note.Attachment,
    limit: Int = recognizedTextLimit
) -> [String: Value] {
    labeledReadings(attachment.handwritingText, key: "handwritingText", limit: limit)
}

private func labeledReadings(_ stored: String?, key: String, limit: Int) -> [String: Value] {
    guard let stored else { return [:] }
    let text = firstReadings(of: stored)
    guard !text.isEmpty else { return [:] }
    guard text.count > limit else { return [key: .string(text)] }
    return [
        key: .string(String(text.prefix(limit))),
        "\(key)Truncated": true,
    ]
}

/// Recognized text without the alternative readings that Notes stores after each line
/// on lines that start with a tab, and without surrounding whitespace.
///
/// Observed in `ZOCRSUMMARY` (`Attachment.recognizedText`) on real macOS Notes screenshots,
/// where each recognized line is followed by one or more tab-indented alternate OCR readings.
/// TopoText does not document this format; lines without a leading tab are left untouched.
func firstReadings(of recognized: String) -> String {
    recognized.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .filter { !$0.hasPrefix("\t") }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Tracks how many characters of recognized and handwriting text one tool result may still carry.
private struct RecognizedTextBudget {
    var remaining: Int
    var perAttachmentLimit: Int
    var truncated = false

    var isExhausted: Bool { remaining <= 0 && truncated }

    mutating func properties(of attachment: TopoText.Note.Attachment) -> [String: Value] {
        guard !isExhausted else { return [:] }
        var properties = take(attachment.recognizedText, key: "recognizedText")
        guard !isExhausted else { return properties }
        properties.merge(take(attachment.handwritingText, key: "handwritingText")) { current, _ in current }
        return properties
    }

    private mutating func take(_ stored: String?, key: String) -> [String: Value] {
        guard let stored, !isExhausted else { return [:] }
        let text = firstReadings(of: stored)
        guard !text.isEmpty else { return [:] }
        guard remaining > 0 else {
            truncated = true
            return [:]
        }
        let limit = min(perAttachmentLimit, remaining)
        if text.count <= limit {
            remaining -= text.count
            return [key: .string(text)]
        }
        if remaining < perAttachmentLimit {
            truncated = true
        }
        remaining -= limit
        return [
            key: .string(String(text.prefix(limit))),
            "\(key)Truncated": true,
        ]
    }
}

/// Recognized and handwriting text entries for `notes_read`, together with whether the whole-result limit was hit.
struct ImageTextList: Sendable {
    var values: [Value]
    /// `true` when the whole-result recognized-text limit cut or left out text from one or more attachments.
    var truncated: Bool
}

/// The attachments of a note that have recognized or handwriting text, for `notes_read`, in the order they appear.
///
/// Each has the attachment's `@id` (the same one `notes_attachments` lists), its `kind`,
/// and the properties of `recognizedTextProperties(of:limit:)` and `handwritingTextProperties(of:limit:)`.
/// Total recognized and handwriting text across the result is capped at `totalLimit` characters.
func imageTextValues(
    in content: TopoText.Note.Content,
    limit: Int = recognizedTextLimit,
    totalLimit: Int = recognizedTextTotalLimit
) -> ImageTextList {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var values: [Value] = []
    var budget = RecognizedTextBudget(remaining: totalLimit, perAttachmentLimit: limit)
    for paragraph in content.paragraphs {
        for attachment in paragraph.runs.compactMap(\.attachment) {
            if budget.isExhausted { break }
            guard !attachment.kind.isInline, seen.insert(attachment.id).inserted else { continue }
            let text = budget.properties(of: attachment)
            guard !text.isEmpty else { continue }
            var object: [String: Value] = [
                "@id": .string(attachment.id.description),
                "kind": .string(attachment.kind.label),
            ]
            object.merge(text) { current, _ in current }
            values.append(.object(object))
        }
        if budget.isExhausted { break }
    }
    return ImageTextList(values: values, truncated: budget.truncated)
}

/// A folder's place in the folder tree, for `folderPath(of:in:)`.
struct FolderNode: Sendable, Hashable {
    var id: TopoText.Folder.ID
    var name: String
    var parentID: TopoText.Folder.ID?
    var accountName: String?
    /// Whether this is an account's Recently Deleted folder.
    var isRecentlyDeleted = false
}

/// The folders that sit inside a Recently Deleted folder, at any depth: folders that were deleted
/// and that Notes keeps there until they are removed for good. A parent loop ends the walk.
func foldersInRecentlyDeleted(_ folders: [FolderNode]) -> Set<TopoText.Folder.ID> {
    let nodes = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var hidden: Set<TopoText.Folder.ID> = []
    for folder in folders {
        var visited: Set<TopoText.Folder.ID> = [folder.id]
        var parentID = folder.parentID
        while let id = parentID, let parent = nodes[id], visited.insert(id).inserted {
            if parent.isRecentlyDeleted {
                hidden.insert(folder.id)
                break
            }
            parentID = parent.parentID
        }
    }
    return hidden
}

/// Returns the names from the outermost folder to the folder, joined with `/`.
///
/// A folder whose parent is not in the list, or whose parents form a loop, is the start of the path.
func folderPath(of id: TopoText.Folder.ID, in folders: [FolderNode]) -> String? {
    let nodes = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    guard var node = nodes[id] else { return nil }
    var names = [node.name]
    var visited: Set<TopoText.Folder.ID> = [id]
    while let parentID = node.parentID, let parent = nodes[parentID], visited.insert(parentID).inserted {
        names.append(parent.name)
        node = parent
    }
    return names.reversed().joined(separator: "/")
}

/// Counts of notes, for `notes_stats`.
struct NoteStatistics: Sendable, Equatable {
    /// The most pages of notes that a summary reads, 100 notes each, so a huge library can't stall a call.
    static let pageLimit = 100

    private(set) var total = 0
    private(set) var pinned = 0
    private(set) var locked = 0
    private(set) var recentlyDeleted = 0
    private(set) var oldestModification: Date?
    private(set) var newestModification: Date?
    private var byAccount: [String: Int] = [:]
    /// Whether the summary stopped before the last note.
    var isTruncated = false

    /// Adds a note. Notes in Recently Deleted count toward `recentlyDeleted` only.
    mutating func add(
        isPinned: Bool,
        isLocked: Bool,
        isRecentlyDeleted: Bool,
        account: String?,
        modificationDate: Date?
    ) {
        if isRecentlyDeleted {
            recentlyDeleted += 1
            return
        }
        total += 1
        if isPinned { pinned += 1 }
        if isLocked { locked += 1 }
        byAccount[account ?? "Unknown", default: 0] += 1
        if let modificationDate {
            oldestModification = min(oldestModification ?? modificationDate, modificationDate)
            newestModification = max(newestModification ?? modificationDate, modificationDate)
        }
    }

    var value: Value {
        var object: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "Dataset",
            "name": "Notes Statistics",
            "numberOfItems": .int(total),
            "numberOfPinnedItems": .int(pinned),
            "numberOfLockedItems": .int(locked),
            "numberOfRecentlyDeletedItems": .int(recentlyDeleted),
            "numberOfItemsByAccount": .object(byAccount.mapValues { .int($0) }),
        ]
        if let oldestModification {
            object["oldestDateModified"] = .string(oldestModification.formatted(.iso8601))
        }
        if let newestModification {
            object["newestDateModified"] = .string(newestModification.formatted(.iso8601))
        }
        if isTruncated {
            object["description"] = .string(
                "The summary stopped after \(Self.pageLimit * 100) notes, so a larger library has more than it counts."
            )
        }
        return .object(object)
    }
}

// MARK: - Search

/// The notes in a search result that the filters read.
protocol FilterableNote: Sendable {
    var id: TopoText.Note.ID { get }
    var isPinned: Bool { get }
    var isLocked: Bool { get }
    var creationDate: Date? { get }
}

extension TopoText.Note: FilterableNote {}

/// One page of a search, as `Store.SearchResult` reports it.
struct SearchPage<Note: FilterableNote>: Sendable {
    var notes: [Note]
    var nextCursor: TopoText.Note.FetchRequest.Cursor?
    var scannedNoteCount: Int
    var unreadableNoteIDs: [TopoText.Note.ID]
}

/// What `searchNotes` reads from the database, so that tests can stand in for it.
protocol NoteSearchSource {
    associatedtype Note: FilterableNote
    func search(_ request: TopoText.Note.FetchRequest) throws -> SearchPage<Note>
    /// Returns `nil` if the database can't supply tags.
    func tags(for ids: [TopoText.Note.ID]) throws -> [TopoText.Note.ID: [TopoText.Note.Tag]]?
    func content(for id: TopoText.Note.ID) throws -> TopoText.Note.Content
}

/// A snapshot of the Notes database as a source of notes.
struct SnapshotNoteSource: NoteSearchSource {
    let snapshot: TopoText.Store.Snapshot

    func search(_ request: TopoText.Note.FetchRequest) throws -> SearchPage<TopoText.Note> {
        let result = try snapshot.search(request)
        return SearchPage(
            notes: result.notes,
            nextCursor: result.nextCursor,
            scannedNoteCount: result.scannedNoteCount,
            unreadableNoteIDs: result.unreadableNoteIDs
        )
    }

    func tags(for ids: [TopoText.Note.ID]) throws -> [TopoText.Note.ID: [TopoText.Note.Tag]]? {
        try readIfSupported { try snapshot.tags(for: ids) }
    }

    func content(for id: TopoText.Note.ID) throws -> TopoText.Note.Content {
        try snapshot.content(for: id)
    }
}

/// A tag filter was requested, but the database can't supply tag records.
struct NoteTagsUnavailableError: LocalizedError {
    var errorDescription: String? {
        "This Notes database can't supply tags, so the tag filter can't be applied. Remove the tag filter and try again."
    }
}

/// One page of notes, after the filters that TopoText can't apply.
struct NotesPage<Note: FilterableNote>: Sendable {
    enum StoppedEarly: Sendable {
        case contentRead
        case metadataScan
    }

    var notes: [Note] = []
    var nextCursor: TopoText.Note.FetchRequest.Cursor?
    var unreadableNoteIDs: [TopoText.Note.ID] = []
    /// What the contents of each note hold, for the notes whose contents were read.
    var traits: [TopoText.Note.ID: NoteTraits] = [:]
    /// The contents of the returned notes that the filters already read, so `matchedIn` doesn't read them again.
    var contents: [TopoText.Note.ID: TopoText.Note.Content] = [:]
    /// Whether the search hit a scan limit before filling the page.
    var stoppedEarly: StoppedEarly?
}

// MARK: - Where a query matched

/// Where a text query matched in a note, for `matchedIn` in `notes_fetch`.
enum NoteMatchField: String, Sendable {
    case title
    /// The body, with its tags, table cells, link cards, and attachment titles and file names.
    case text
    /// The text Notes recognized in images and scans.
    case imageText
    /// The text Notes recognized in handwriting in drawings.
    case handwriting
}

/// The text of a note that a query is matched against, split as `matchedIn` reports it.
///
/// This mirrors TopoText 0.4.1's `Note.Content.searchableText`, which is internal to TopoText
/// (`Sources/TopoText/Store/SearchText.swift`): one line per paragraph, an attachment's text in place of its
/// object replacement character, and a non-inline attachment on lines of its own. TopoText appends an
/// attachment's recognized and handwriting text to the same string; here they are kept apart
/// as `imageText` and `handwriting`, one entry per attachment, so a match can be placed.
struct NoteSearchTexts: Sendable, Equatable {
    var text: String
    var imageText: [String]
    var handwriting: [String]

    init(content: TopoText.Note.Content) {
        var images: [String] = []
        var handwriting: [String] = []
        text = Self.text(of: content, images: &images, handwriting: &handwriting)
        imageText = images
        self.handwriting = handwriting
    }

    private static func text(
        of content: TopoText.Note.Content,
        images: inout [String],
        handwriting: inout [String]
    ) -> String {
        content.paragraphs.map { paragraph in
            paragraph.runs.map { run in
                guard let attachment = run.attachment else {
                    return run.text.replacingOccurrences(of: "\u{FFFC}", with: "")
                        .replacingOccurrences(of: "\u{2028}", with: "\n")
                }
                let text = text(of: attachment, images: &images, handwriting: &handwriting)
                return attachment.kind.isInline || text.isEmpty ? text : "\n\(text)\n"
            }.joined()
        }.joined(separator: "\n")
    }

    /// The attachment's text without its recognized text, which goes to `images`,
    /// and its handwriting text, which goes to `handwriting`.
    private static func text(
        of attachment: TopoText.Note.Attachment,
        images: inout [String],
        handwriting: inout [String]
    ) -> String {
        if let recognized = attachment.recognizedText, !recognized.isEmpty { images.append(recognized) }
        if let written = attachment.handwritingText, !written.isEmpty { handwriting.append(written) }
        let parts: [String?]
        switch attachment.kind {
        case .hashtag, .mention, .noteLink, .calculation, .inlineText:
            parts = [attachment.displayText]
        case .table:
            let cells = attachment.table?.rows.map { row in
                row.map { text(of: $0, images: &images, handwriting: &handwriting) }.joined(separator: "\t")
            }.joined(separator: "\n")
            parts = [cells ?? attachment.summary]
        case .webLink:
            parts = [attachment.title, attachment.url?.absoluteString]
        default:
            parts = [attachment.title, attachment.fileName]
        }
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// The fields of a note that contain a text query, matched as TopoText matches
/// (`Database.match(_:in:)` in `Sources/TopoText/Store/Database+Notes.swift`):
/// the query trimmed of surrounding white space, found as a substring ignoring case and diacritics.
///
/// A note's preview isn't a field here, and neither is a match that spans fields,
/// so the result can be empty for a note that TopoText matched.
/// - Parameters:
///   - content: The note's contents, or `nil` if they can't be read (a locked note, for one),
///     in which case only the title is checked.
/// - Returns: The matching fields in the order title, text, imageText, handwriting; empty if the query is blank.
func noteMatchFields(query: String, title: String, content: TopoText.Note.Content?) -> [NoteMatchField] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return [] }
    func matches(_ text: String) -> Bool {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
    var fields: [NoteMatchField] = []
    if matches(title) { fields.append(.title) }
    if let content {
        let texts = NoteSearchTexts(content: content)
        if matches(texts.text) { fields.append(.text) }
        if texts.imageText.contains(where: matches) { fields.append(.imageText) }
        if texts.handwriting.contains(where: matches) { fields.append(.handwriting) }
    }
    return fields
}

/// Searches the notes, then keeps those that pass the filter.
///
/// `FetchRequest` filters by text, folder, and modification date only,
/// so this asks for as many notes as the page still needs and filters them,
/// until the page is full or the notes run out.
/// Every page it asks for is examined to its end, so `nextCursor` skips no note.
/// The scan budget counts the notes the search examined, not the notes it
/// returned. Each request's `limit` and `scanLimit` are capped by what is left
/// of the budget, so a text query with few matches cannot scan past it.
func searchNotes<Source: NoteSearchSource>(
    _ request: TopoText.Note.FetchRequest,
    filter: NoteFilter,
    scanLimit: Int,
    contentReadLimit: Int,
    in source: Source
) throws -> NotesPage<Source.Note> {
    let wanted = request.limit
    var request = request
    var page = NotesPage<Source.Note>()
    var read = 0
    var scanned = 0
    func noteUnreadable(_ id: TopoText.Note.ID) {
        if !page.unreadableNoteIDs.contains(id) { page.unreadableNoteIDs.append(id) }
    }
    while page.notes.count < wanted {
        let remaining = scanLimit - scanned
        guard remaining > 0 else {
            page.stoppedEarly = .metadataScan
            break
        }
        // Cap the page and the notes examined by what is left of the scan budget.
        request.limit = min(wanted - page.notes.count, remaining)
        request.scanLimit = min(request.scanLimit, remaining)
        let result = try source.search(request)
        scanned += result.scannedNoteCount
        // Unreadable notes are reported whether or not they matched.
        result.unreadableNoteIDs.forEach(noteUnreadable)
        // Tags come from the same records the note's `keywords` come from.
        var tags: [TopoText.Note.ID: [TopoText.Note.Tag]] = [:]
        if filter.needsTags {
            guard let found = try source.tags(for: result.notes.map(\.id)) else {
                throw NoteTagsUnavailableError()
            }
            tags = found
        }
        for note in result.notes {
            guard
                filter.matches(isPinned: note.isPinned, isLocked: note.isLocked, creationDate: note.creationDate)
            else { continue }
            guard filter.matches(sharingOf: note.id) else { continue }
            guard filter.matches(quickNoteOf: note.id) else { continue }
            guard filter.matches(tags: tags[note.id] ?? []) else { continue }
            guard filter.needsContents else {
                page.notes.append(note)
                continue
            }
            read += 1
            do {
                let content = try source.content(for: note.id)
                let traits = NoteTraits(content: content)
                guard filter.matches(traits) else { continue }
                page.traits[note.id] = traits
                page.contents[note.id] = content
                page.notes.append(note)
            } catch is TopoText.NotesError {
                // A locked note or a damaged one can't be checked against the filter.
                noteUnreadable(note.id)
            }
        }
        page.nextCursor = result.nextCursor
        guard result.nextCursor != nil else { break }
        request.cursor = result.nextCursor
        if page.notes.count < wanted {
            if read >= contentReadLimit {
                page.stoppedEarly = .contentRead
                break
            }
            if scanned >= scanLimit {
                page.stoppedEarly = .metadataScan
                break
            }
        }
    }
    return page
}

// MARK: - Link cards

/// A link card (a `public.url` attachment, such as the card the Threads share sheet adds):
/// the address, title and summary that Notes keeps on the attachment's row.
struct NoteLinkCard: Equatable, Sendable {
    /// The attachment's UUID.
    let id: String
    let url: String
    let title: String?
    let summary: String?
}

/// Looks up a scripted note's link cards, by the note's scripting id.
typealias NotesLinkCardLookup = @Sendable (String) async throws -> [NoteLinkCard]

/// The link cards of a note that have an address, in the order they appear.
func noteLinkCards(in content: TopoText.Note.Content) -> [NoteLinkCard] {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var cards: [NoteLinkCard] = []
    for paragraph in content.paragraphs {
        for attachment in paragraph.runs.compactMap(\.attachment) {
            guard attachment.kind == .webLink, let url = attachment.url?.absoluteString,
                seen.insert(attachment.id).inserted
            else { continue }
            cards.append(
                NoteLinkCard(
                    id: attachment.id.description,
                    url: url,
                    title: attachment.title.flatMap { $0.isEmpty ? nil : $0 },
                    summary: attachment.summary.flatMap { $0.isEmpty ? nil : $0 }
                )
            )
        }
    }
    return cards
}

enum NotesLinkCardMarkdown {
    /// The Markdown of a note from Notes' HTML leaves a link card out, so each card whose address
    /// isn't already in the text follows it as `[title](url)` on a line of its own.
    static func appending(_ cards: [NoteLinkCard], to markdown: String) -> String {
        let missing = cards.filter { !markdown.contains($0.url) }
        guard !missing.isEmpty else { return markdown }
        let lines = missing.map { card -> String in
            let title = (card.title ?? card.url)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            return "[\(title)](\(card.url))"
        }
        let body = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return (body.isEmpty ? "" : body + "\n\n") + lines.joined(separator: "\n\n")
    }
}

// MARK: - Recent changes

/// One note's place in a recent-changes listing: its identifier and modification date.
struct RecentChangeRow: Equatable, Sendable {
    let id: String
    let modified: Date?
}

/// The lower bound of a `changed_after` listing, as the engine's parser reads it.
enum RecentChangeBound: Equatable, Sendable {
    /// `start`: no lower bound, oldest first from the beginning.
    case start
    /// A checkpoint or ISO date: rows modified strictly after the timestamp (in Core Data seconds).
    case timestamp(Double)
    /// A change cursor issued by `notes_recent_changes`: rows strictly after (timestamp, identifier).
    case cursor(timestamp: Double, id: String)
}

/// A recent-changes argument the parser refused, worded as the engine words it.
struct RecentChangeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The exact stored modification time as hexadecimal floating point, formatted as Python's
/// `float.hex()` formats it (the engine's `apple:` checkpoints), so a checkpoint names the
/// same instant on either side of the migration.
func hexFloatString(_ value: Double) -> String {
    guard value != 0 else { return value.sign == .minus ? "-0x0.0p+0" : "0x0.0p+0" }
    guard value.isFinite else { return value.sign == .minus ? "-inf" : "inf" }
    let bits = value.bitPattern
    let sign = bits >> 63 != 0 ? "-" : ""
    let exponentField = Int((bits >> 52) & 0x7FF)
    let fraction = bits & ((UInt64(1) << 52) - 1)
    let leading: UInt64
    let exponent: Int
    if exponentField == 0 {
        leading = 0
        exponent = -1022
    } else {
        leading = 1
        exponent = exponentField - 1023
    }
    var fractionHex = String(fraction, radix: 16)
    fractionHex = String(repeating: "0", count: 13 - fractionHex.count) + fractionHex
    return "\(sign)0x\(leading).\(fractionHex)p\(exponent >= 0 ? "+" : "")\(exponent)"
}

/// Reads hexadecimal floating point as Python's `float.fromhex` writes it, or `nil` if it is not that.
func parseHexFloat(_ text: String) -> Double? {
    var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    var sign = 1.0
    if text.hasPrefix("-") {
        sign = -1
        text = String(text.dropFirst())
    } else if text.hasPrefix("+") {
        text = String(text.dropFirst())
    }
    guard text.hasPrefix("0x") || text.hasPrefix("0X") else { return nil }
    text = String(text.dropFirst(2))
    var exponent = 0
    var mantissa = text
    if let pIndex = text.firstIndex(where: { $0 == "p" || $0 == "P" }) {
        guard let parsed = Int(text[text.index(after: pIndex)...]) else { return nil }
        exponent = parsed
        mantissa = String(text[..<pIndex])
    }
    let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return nil }
    var value = 0.0
    var sawDigit = false
    for character in parts[0] {
        guard let digit = character.hexDigitValue else { return nil }
        sawDigit = true
        value = value * 16 + Double(digit)
    }
    if parts.count == 2 {
        var scale = 1.0 / 16
        for character in parts[1] {
            guard let digit = character.hexDigitValue else { return nil }
            sawDigit = true
            value += Double(digit) * scale
            scale /= 16
        }
    }
    guard sawDigit, (-4000 ... 4000).contains(exponent) else { return nil }
    if exponent > 0 {
        for _ in 0 ..< exponent { value *= 2 }
    } else {
        for _ in 0 ..< (-exponent) { value /= 2 }
    }
    guard value.isFinite else { return nil }
    return sign * value
}

/// The engine's `apple:` checkpoint for a modification date, or `nil` when the note has none.
func appleCheckpointToken(for date: Date?) -> String? {
    date.map { "apple:\(hexFloatString($0.timeIntervalSinceReferenceDate))" }
}

/// This tool's change cursor for one row: its exact timestamp, then its identifier,
/// so pages reach every row even when timestamps repeat.
func changeCursorToken(id: String, modified: Date?) -> String {
    let timestamp = modified?.timeIntervalSinceReferenceDate ?? 0
    return "imcp-changes-v1:\(hexFloatString(timestamp)):\(id)"
}

/// The timestamp (in Core Data seconds) a `since` argument names: an `apple:` checkpoint
/// or an ISO 8601 date, which a naive value reads as local time, as the engine reads it.
func appleSeconds(fromSinceText text: String) throws -> Double {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("apple:") {
        guard let value = parseHexFloat(String(trimmed.dropFirst(6))), value.isFinite else {
            throw RecentChangeError(message: "Invalid Notes checkpoint: '\(text)'")
        }
        return value
    }
    guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: trimmed) else {
        throw RecentChangeError(
            message: "Invalid since value: '\(text)'. Use an ISO-8601 date or datetime, "
                + "e.g. 2026-08-01 or 2026-08-01T09:30:00+02:00"
        )
    }
    return parsed.date.timeIntervalSinceReferenceDate
}

/// The bound a `changed_after` argument names: `start`, a cursor this tool issued, a cursor
/// the engine issued (its row-id tiebreak cannot be honoured on this side, so it reads as its
/// timestamp), an `apple:` checkpoint, or an ISO 8601 date.
func recentChangeBound(from text: String) throws -> RecentChangeBound {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == "start" { return .start }
    for prefix in ["imcp-changes-v1:", "notesctl-changes-v1:"] {
        guard trimmed.hasPrefix(prefix) else { continue }
        let rest = String(trimmed.dropFirst(prefix.count))
        guard let colon = rest.lastIndex(of: ":") else {
            throw RecentChangeError(
                message: "Invalid change cursor: '\(text)'. Pass a changeCursor from a prior row unchanged"
            )
        }
        let suffix = String(rest[rest.index(after: colon)...])
        guard let timestamp = parseHexFloat(String(rest[..<colon])), timestamp.isFinite, !suffix.isEmpty
        else {
            throw RecentChangeError(
                message: "Invalid change cursor: '\(text)'. Pass a changeCursor from a prior row unchanged"
            )
        }
        if prefix == "imcp-changes-v1:" {
            return .cursor(timestamp: timestamp, id: suffix)
        }
        guard suffix.allSatisfy(\.isNumber) else {
            throw RecentChangeError(
                message: "Invalid change cursor: '\(text)'. Pass a changeCursor from a prior row unchanged"
            )
        }
        return .timestamp(timestamp)
    }
    return .timestamp(try appleSeconds(fromSinceText: trimmed))
}

/// One page of recent changes, ordered as the engine orders it: newest first by default
/// (with `since` keeping only what changed strictly after its timestamp), oldest first
/// under `changed_after`, every row placed by timestamp then identifier.
func recentChangePage(
    rows: [RecentChangeRow],
    limit: Int,
    since: Double?,
    changedAfter: RecentChangeBound?
) throws -> [RecentChangeRow] {
    if since != nil && changedAfter != nil {
        throw RecentChangeError(message: "Use either since or changed_after, not both")
    }
    func key(of row: RecentChangeRow) -> Double {
        row.modified?.timeIntervalSinceReferenceDate ?? 0
    }
    if let changedAfter {
        let kept = rows.filter { row in
            switch changedAfter {
            case .start:
                return true
            case .timestamp(let timestamp):
                return key(of: row) > timestamp
            case .cursor(let timestamp, let id):
                return key(of: row) > timestamp || (key(of: row) == timestamp && row.id > id)
            }
        }
        let sorted = kept.sorted { (key(of: $0), $0.id) < (key(of: $1), $1.id) }
        return Array(sorted.prefix(max(0, limit)))
    }
    let kept = rows.filter { row in
        guard let since else { return true }
        return key(of: row) > since
    }
    // A note with no modification date sorts after every dated one, as in a store search.
    func latestKey(of row: RecentChangeRow) -> Double {
        row.modified?.timeIntervalSinceReferenceDate ?? -Double.infinity
    }
    let sorted = kept.sorted { (latestKey(of: $0), $0.id) > (latestKey(of: $1), $1.id) }
    return Array(sorted.prefix(max(0, limit)))
}

/// The index of a note's lead visual among its attachment kind labels, in body order:
/// the first image, or when there is none the first scan or drawing, as the engine picks it.
func firstImageIndex(kinds: [String]) -> Int? {
    if let index = kinds.firstIndex(of: "image") { return index }
    return kinds.firstIndex { ["scannedDocument", "scan", "drawing"].contains($0) }
}

/// How many checklist items a note holds and how many of them are checked.
func checklistCounts(in content: TopoText.Note.Content) -> (total: Int, done: Int) {
    var total = 0
    var done = 0
    for paragraph in content.paragraphs where paragraph.style.kind == .checklist {
        total += 1
        if paragraph.style.isChecked { done += 1 }
    }
    return (total, done)
}

/// The facet an attachment's type identifier names, classified as the engine classifies it:
/// one facet per addressable kind, `other` for everything unrecognized.
func attachmentFacetKind(forUTI uti: String?) -> String {
    guard let uti, !uti.isEmpty else { return "other" }
    let lowered = uti.lowercased()
    if lowered == "public.url" || lowered == "com.apple.notes.inlinetextattachment.link"
        || lowered.hasPrefix("public.url")
    {
        return "url"
    }
    if lowered.contains("audio") || lowered == "public.mp3" { return "audio" }
    if lowered.contains("video") || lowered.contains("movie") || lowered.hasPrefix("public.mpeg")
        || lowered == "public.avi"
    {
        return "video"
    }
    if lowered.contains("pdf") || lowered == "com.adobe.pdf" { return "pdf" }
    if lowered == "com.apple.paper" || lowered.contains("drawing") || lowered.contains("pencilkit") {
        return "drawing"
    }
    if lowered.contains("scan") { return "scan" }
    if lowered.contains("table") || lowered.contains("mergable") { return "table" }
    if lowered.contains("map") { return "map" }
    if lowered.contains("image")
        || ["public.tiff", "public.heif", "com.compuserve.gif", "org.webmproject.webp", "com.microsoft.bmp"]
            .contains(lowered)
        || lowered.hasPrefix("public.jpeg") || lowered.hasPrefix("public.png") || lowered.hasPrefix("public.heic")
    {
        return "image"
    }
    return "other"
}

// MARK: - Boolean search

/// A Boolean search query refused to parse, worded as the engine words it.
struct NotesSearchQueryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One leaf predicate of a Boolean search: a field, an operator, and its value.
struct BooleanNoteTerm: Equatable, Sendable {
    var field: String
    var op: String
    var value: BooleanTermValue
}

/// The value of a `BooleanNoteTerm`.
enum BooleanTermValue: Equatable, Sendable {
    case text(String)
    case bool(Bool)
    case int(Int)
    /// A calendar day, at the start of that day.
    case day(Date)
}

// The Boolean query language below is ported from NotesCTL's search_query.py
// (Federico Viticci, MIT licensed): its tokenizer, grammar, field vocabulary, and
// term semantics, so `notes_fetch` with a `structuredQuery` reads the same queries
// the engine's `notes_search` reads. The note a query runs against is the native
// `BooleanNoteView` instead of the engine's lazy one.

/// A Boolean search over note fields, as `AND`/`OR`/`NOT` over terms.
indirect enum BooleanNoteQuery: Equatable, Sendable {
    case and(BooleanNoteQuery, BooleanNoteQuery)
    case or(BooleanNoteQuery, BooleanNoteQuery)
    case not(BooleanNoteQuery)
    case term(BooleanNoteTerm)

    /// Whether any term reads the named field.
    func usesField(_ field: String) -> Bool {
        switch self {
        case .and(let left, let right), .or(let left, let right):
            return left.usesField(field) || right.usesField(field)
        case .not(let child):
            return child.usesField(field)
        case .term(let term):
            return term.field == field
        }
    }

    /// Whether this note matches.
    func evaluate(view: BooleanNoteView) -> Bool {
        switch self {
        case .and(let left, let right):
            return left.evaluate(view: view) && right.evaluate(view: view)
        case .or(let left, let right):
            return left.evaluate(view: view) || right.evaluate(view: view)
        case .not(let child):
            return !child.evaluate(view: view)
        case .term(let term):
            return Self.matches(term, view: view)
        }
    }

    private static func matches(_ term: BooleanNoteTerm, view: BooleanNoteView) -> Bool {
        switch term.op {
        case "contains":
            guard case .text(let needleText) = term.value else { return false }
            let needle = needleText.lowercased()
            if needle.isEmpty { return true }
            let haystack: String
            switch term.field {
            case "text":
                haystack = view.title + "\n" + view.body
            case "title":
                haystack = view.title
            default:
                haystack = view.body
            }
            return haystack.lowercased().contains(needle)
        case "eq":
            guard case .text(let targetText) = term.value else { return false }
            let target = targetText.lowercased()
            if term.field == "tag" {
                return view.tags.contains {
                    String($0.drop(while: { $0 == "#" })).lowercased() == target
                }
            }
            if term.field == "folder" || term.field == "account" {
                let identifier = term.field == "folder" ? view.folderIdentifier : view.accountIdentifier
                if !target.isEmpty && identifier.lowercased() == target { return true }
                let name = term.field == "folder" ? view.folder : view.account
                return name.lowercased() == target
            }
            return false
        case "bool":
            guard case .bool(let wanted) = term.value else { return false }
            return view.boolField(term.field) == wanted
        case ">", "<", ">=", "<=", "=":
            switch term.value {
            case .int(let target):
                guard let words = view.words else { return false }
                return compare(words, target, op: term.op)
            case .day(let target):
                let date = term.field == "created" ? view.created : view.modified
                guard let date else { return false }
                return compare(Calendar.current.startOfDay(for: date), target, op: term.op)
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func compare<T: Comparable>(_ left: T, _ right: T, op: String) -> Bool {
        switch op {
        case ">": return left > right
        case "<": return left < right
        case ">=": return left >= right
        case "<=": return left <= right
        default: return left == right
        }
    }
}

/// What a Boolean search reads of one note.
/// A field that can't be read (the body of a locked note, for one) is empty or `nil`,
/// which the evaluator treats as not matching, never as empty text that matches.
struct BooleanNoteView: Sendable {
    var title = ""
    var body = ""
    var folder = ""
    var folderIdentifier = ""
    var account = ""
    var accountIdentifier = ""
    var tags: [String] = []
    var pinned = false
    var locked = false
    var shared = false
    var quicknote = false
    var hasChecklist = false
    var hasAttachment = false
    var hasLink = false
    var hasDrawing = false
    /// The facets the note's attachments classify to, as `attachmentFacetKind` names them.
    var attachmentKinds: Set<String> = []
    var checklistDone = false
    var checklistOpen = false
    /// The note's word count, or `nil` when its contents couldn't be read.
    var words: Int?
    var created: Date?
    var modified: Date?

    /// The Boolean field a term names.
    func boolField(_ field: String) -> Bool {
        switch field {
        case "pinned": return pinned
        case "locked": return locked
        case "shared": return shared
        case "quicknote": return quicknote
        case "has_link": return hasLink
        case "has_attachment": return hasAttachment
        case "has_checklist": return hasChecklist
        case "has_drawing": return hasDrawing
        case "checklist_done": return checklistDone
        case "checklist_open": return checklistOpen
        default:
            return field.hasPrefix("has_") && attachmentKinds.contains(String(field.dropFirst(4)))
        }
    }
}

private let booleanTextFields: Set<String> = ["title", "body", "text"]
private let booleanStringFields: Set<String> = ["folder", "account"]
private let booleanDateFields: Set<String> = ["created", "modified"]
private let booleanNumberFields: Set<String> = ["words"]
private let booleanBoolFields: Set<String> = ["pinned", "locked", "shared", "quicknote"]
private let booleanAttachmentKindFacets: Set<String> = [
    "image", "video", "audio", "pdf", "url", "scan", "map", "table",
]
private let booleanHasFacets: Set<String> = Set(["link", "attachment", "checklist", "drawing"])
    .union(booleanAttachmentKindFacets)
private let booleanChecklistStates: [String: String] = ["done": "checklist_done", "open": "checklist_open"]

/// Parses a Boolean search query, or throws the engine's refusal for a malformed one.
func parseBooleanNoteQuery(_ text: String) throws -> BooleanNoteQuery {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw NotesSearchQueryError(message: "empty query")
    }
    let tokens = try tokenizeBooleanQuery(text)
    guard !tokens.isEmpty else {
        throw NotesSearchQueryError(message: "empty query")
    }
    guard tokens.count <= 256 else {
        throw NotesSearchQueryError(message: "query exceeds the 256-token complexity limit")
    }
    var nesting = 0
    for token in tokens {
        switch token.kind {
        case .leftParen:
            nesting += 1
            guard nesting <= 64 else {
                throw NotesSearchQueryError(message: "query exceeds the 64-level nesting limit")
            }
        case .rightParen:
            nesting = max(0, nesting - 1)
        default:
            break
        }
    }
    return try BooleanQueryParser(tokens: tokens).parse()
}

private struct BooleanQueryToken {
    enum Kind {
        case leftParen, rightParen, and, or, not, minus, word
    }

    var kind: Kind
    var value: String
    var quoted = false
}

private func tokenizeBooleanQuery(_ text: String) throws -> [BooleanQueryToken] {
    let characters = Array(text)
    var tokens: [BooleanQueryToken] = []
    var index = 0
    while index < characters.count {
        let character = characters[index]
        if character.isWhitespace {
            index += 1
            continue
        }
        if character == "(" {
            tokens.append(BooleanQueryToken(kind: .leftParen, value: "("))
            index += 1
            continue
        }
        if character == ")" {
            tokens.append(BooleanQueryToken(kind: .rightParen, value: ")"))
            index += 1
            continue
        }
        // A leading - is negation only when it abuts the next term, not a bare dash.
        if character == "-",
            index + 1 < characters.count,
            !characters[index + 1].isWhitespace,
            characters[index + 1] != ")"
        {
            tokens.append(BooleanQueryToken(kind: .minus, value: "-"))
            index += 1
            continue
        }
        let start = index
        var word = ""
        while index < characters.count,
            !characters[index].isWhitespace,
            characters[index] != "(",
            characters[index] != ")"
        {
            if characters[index] == "\"" {
                index += 1
                var quoted = ""
                while index < characters.count && characters[index] != "\"" {
                    // \" and \\ stand for a quote and a backslash, as the workspace writes them.
                    if characters[index] == "\\",
                        index + 1 < characters.count,
                        characters[index + 1] == "\"" || characters[index + 1] == "\\"
                    {
                        index += 1
                    }
                    quoted.append(characters[index])
                    index += 1
                }
                guard index < characters.count else {
                    throw NotesSearchQueryError(message: "unterminated quoted string")
                }
                index += 1
                word += quoted
                continue
            }
            word.append(characters[index])
            index += 1
        }
        let raw = String(characters[start ..< index])
        switch raw.uppercased() {
        case "AND":
            tokens.append(BooleanQueryToken(kind: .and, value: word))
        case "OR":
            tokens.append(BooleanQueryToken(kind: .or, value: word))
        case "NOT":
            tokens.append(BooleanQueryToken(kind: .not, value: word))
        default:
            tokens.append(BooleanQueryToken(kind: .word, value: word, quoted: raw.hasPrefix("\"")))
        }
    }
    return tokens
}

private final class BooleanQueryParser {
    private let tokens: [BooleanQueryToken]
    private var position = 0

    init(tokens: [BooleanQueryToken]) {
        self.tokens = tokens
    }

    private func peek() -> BooleanQueryToken? {
        position < tokens.count ? tokens[position] : nil
    }

    private func next() -> BooleanQueryToken {
        defer { position += 1 }
        return tokens[position]
    }

    func parse() throws -> BooleanNoteQuery {
        let query = try parseOr()
        if let extra = peek() {
            throw NotesSearchQueryError(message: "unexpected token: '\(extra.value)'")
        }
        return query
    }

    private func parseOr() throws -> BooleanNoteQuery {
        var node = try parseAnd()
        while let token = peek(), token.kind == .or {
            _ = next()
            node = .or(node, try parseAnd())
        }
        return node
    }

    private func parseAnd() throws -> BooleanNoteQuery {
        var node = try parseNot()
        while let token = peek(), token.kind != .or, token.kind != .rightParen {
            if token.kind == .and {
                _ = next()
            }
            node = .and(node, try parseNot())
        }
        return node
    }

    private func parseNot() throws -> BooleanNoteQuery {
        if let token = peek(), token.kind == .not || token.kind == .minus {
            _ = next()
            return .not(try parseNot())
        }
        return try parsePrimary()
    }

    private func parsePrimary() throws -> BooleanNoteQuery {
        guard let token = peek() else {
            throw NotesSearchQueryError(message: "unexpected end of query")
        }
        switch token.kind {
        case .leftParen:
            _ = next()
            let node = try parseOr()
            guard let closing = peek(), closing.kind == .rightParen else {
                throw NotesSearchQueryError(message: "missing closing parenthesis")
            }
            _ = next()
            return node
        case .rightParen:
            throw NotesSearchQueryError(message: "unexpected ')'")
        case .and, .or:
            throw NotesSearchQueryError(message: "unexpected operator '\(token.value)'")
        case .not, .minus:
            return try parseNot()
        case .word:
            _ = next()
            return try booleanTerm(token.value, quoted: token.quoted)
        }
    }
}

private func booleanTerm(_ word: String, quoted: Bool) throws -> BooleanNoteQuery {
    if quoted {
        // A quoted phrase is literal text, never a field, facet, or boolean.
        return .term(BooleanNoteTerm(field: "text", op: "contains", value: .text(word)))
    }
    guard let colon = word.firstIndex(of: ":") else {
        // A bareword equal to a Boolean field name is a truthy facet; anything else is text.
        if booleanBoolFields.contains(word.lowercased()) {
            return .term(BooleanNoteTerm(field: word.lowercased(), op: "bool", value: .bool(true)))
        }
        return .term(BooleanNoteTerm(field: "text", op: "contains", value: .text(word)))
    }
    let field = String(word[..<colon])
    let value = String(word[word.index(after: colon)...])
    let key = field.lowercased()
    if key == "has" {
        let facet = value.lowercased()
        guard booleanHasFacets.contains(facet) else {
            throw NotesSearchQueryError(
                message: "unknown facet has:'\(value)'; choose from "
                    + booleanHasFacets.sorted().joined(separator: ", ")
            )
        }
        return .term(BooleanNoteTerm(field: "has_\(facet)", op: "bool", value: .bool(true)))
    }
    if key == "checklist" {
        let state = value.lowercased()
        guard let termField = booleanChecklistStates[state] else {
            throw NotesSearchQueryError(
                message: "unknown checklist state '\(value)'; choose from "
                    + booleanChecklistStates.keys.sorted().joined(separator: ", ")
            )
        }
        return .term(BooleanNoteTerm(field: termField, op: "bool", value: .bool(true)))
    }
    let knownFields = booleanTextFields.union(booleanStringFields)
        .union(booleanDateFields).union(booleanNumberFields).union(booleanBoolFields)
        .union(["tag", "has", "checklist"])
    guard knownFields.contains(key) else {
        // Not a recognized field: the whole token is literal text, so colons in URLs still match.
        return .term(BooleanNoteTerm(field: "text", op: "contains", value: .text(word)))
    }
    if booleanTextFields.contains(key) {
        return .term(BooleanNoteTerm(field: key, op: "contains", value: .text(value)))
    }
    if booleanStringFields.contains(key) {
        return .term(BooleanNoteTerm(field: key, op: "eq", value: .text(value)))
    }
    if key == "tag" {
        return .term(BooleanNoteTerm(field: "tag", op: "eq", value: .text(String(value.drop(while: { $0 == "#" })))))
    }
    if booleanBoolFields.contains(key) {
        return .term(BooleanNoteTerm(field: key, op: "bool", value: .bool(try booleanBoolValue(value))))
    }
    if booleanDateFields.contains(key) {
        return try booleanDateTerm(field: key, value: value)
    }
    let (op, number) = try booleanNumberValue(field: key, value: value)
    return .term(BooleanNoteTerm(field: key, op: op, value: .int(number)))
}

private func booleanBoolValue(_ value: String) throws -> Bool {
    switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "", "true", "yes", "1":
        return true
    case "false", "no", "0":
        return false
    default:
        throw NotesSearchQueryError(message: "invalid boolean value '\(value)' (use true/false)")
    }
}

/// The comparison a value opens with (`>=`, `<=`, `>`, `<`, or `=` by default) and what follows it.
private func booleanSplitOperator(_ value: String) -> (op: String, rest: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    for op in [">=", "<=", ">", "<", "="] where trimmed.hasPrefix(op) {
        return (op, String(trimmed.dropFirst(op.count)).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return ("=", trimmed)
}

private func booleanDateTerm(field: String, value: String) throws -> BooleanNoteQuery {
    let (op, raw) = booleanSplitOperator(value)
    guard let span = try booleanDateSpan(raw) else {
        throw NotesSearchQueryError(message: "invalid date '\(raw)'; use YYYY-MM-DD")
    }
    guard let end = span.end else {
        return .term(BooleanNoteTerm(field: field, op: op, value: .day(span.start)))
    }
    // A year or month is the range [start, end): created:2025 is any day of 2025,
    // created:>2025 starts on 2026-01-01, created:<=2025-03 ends in March.
    switch op {
    case "=":
        return .and(
            .term(BooleanNoteTerm(field: field, op: ">=", value: .day(span.start))),
            .term(BooleanNoteTerm(field: field, op: "<", value: .day(end)))
        )
    case ">":
        return .term(BooleanNoteTerm(field: field, op: ">=", value: .day(end)))
    case "<=":
        return .term(BooleanNoteTerm(field: field, op: "<", value: .day(end)))
    default:
        return .term(BooleanNoteTerm(field: field, op: op, value: .day(span.start)))
    }
}

/// A full date as (day, `nil`); a month or year as (first day, next first day).
private func booleanDateSpan(_ raw: String) throws -> (start: Date, end: Date?)? {
    func day(_ year: Int, _ month: Int, _ day: Int) -> Date? {
        guard
            let date = Calendar.current.date(
                from: DateComponents(year: year, month: month, day: day)
            )
        else { return nil }
        let made = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return made.year == year && made.month == month && made.day == day ? date : nil
    }
    func digits(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.allSatisfy(\.isNumber) else { return nil }
        return Int(text)
    }
    let dashed = raw.split(separator: "-", omittingEmptySubsequences: false)
    if dashed.count == 3, let year = digits(dashed[0]), let month = digits(dashed[1]), let date = digits(dashed[2]),
        dashed[0].count == 4, dashed[1].count == 2, dashed[2].count == 2, let start = day(year, month, date)
    {
        return (start, nil)
    }
    let slashed = raw.split(separator: "/", omittingEmptySubsequences: false)
    if slashed.count == 3, let year = digits(slashed[0]), let month = digits(slashed[1]),
        let date = digits(slashed[2]),
        slashed[0].count == 4, slashed[1].count == 2, slashed[2].count == 2, let start = day(year, month, date)
    {
        return (start, nil)
    }
    if dashed.count == 2, let year = digits(dashed[0]), let month = digits(dashed[1]),
        dashed[0].count == 4, dashed[1].count == 2, (1 ... 12).contains(month)
    {
        guard let start = day(year, month, 1) else { return nil }
        let endYear = month == 12 ? year + 1 : year
        let endMonth = month == 12 ? 1 : month + 1
        guard endYear <= 9999, let end = day(endYear, endMonth, 1) else {
            throw NotesSearchQueryError(message: "date '\(raw)' is out of range")
        }
        return (start, end)
    }
    if let year = digits(Substring(raw)), raw.count == 4 {
        guard let start = day(year, 1, 1) else { return nil }
        guard year + 1 <= 9999, let end = day(year + 1, 1, 1) else {
            throw NotesSearchQueryError(message: "date '\(raw)' is out of range")
        }
        return (start, end)
    }
    return nil
}

private func booleanNumberValue(field: String, value: String) throws -> (op: String, number: Int) {
    let (op, rest) = booleanSplitOperator(value)
    let digits = rest.hasPrefix("-") ? String(rest.dropFirst()) : rest
    guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let number = Int(rest) else {
        throw NotesSearchQueryError(message: "invalid number filter '\(value)'; use e.g. \(field):>250")
    }
    return (op, number)
}

// MARK: - Body reads

// The block, table, and link shapes below follow the Notes engine's decoded output
// (NotesCTL's notes_proto.py, table_decode.py, and store.py note_links, MIT licensed),
// built from what TopoText reads from the same body. TopoText does not expose a run's
// font name or size, so blocks omit those two engine fields.

private func noteBlockStyleName(_ kind: TopoText.Note.ParagraphStyle.Kind) -> String {
    switch kind {
    case .body: return "body"
    case .title: return "title"
    case .heading: return "heading"
    case .subheading: return "subheading"
    case .monospaced: return "monospaced"
    case .bulletedList: return "bulleted"
    case .dashedList: return "dashed"
    case .numberedList: return "numbered"
    case .checklist: return "checklist"
    }
}

private func noteAlignmentName(_ alignment: TopoText.Note.ParagraphStyle.Alignment?) -> String {
    switch alignment ?? .left {
    case .left: return "left"
    case .center: return "center"
    case .right: return "right"
    case .justified: return "justified"
    }
}

private func noteHighlightName(_ highlight: TopoText.Note.TextRun.Highlight) -> String {
    switch highlight {
    case .purple: return "Purple"
    case .pink: return "Pink"
    case .orange: return "Orange"
    case .mint: return "Mint"
    case .blue: return "Blue"
    }
}

private func noteColorValue(_ color: TopoText.Note.TextRun.Color) -> Value {
    func byte(_ component: Double) -> Int {
        min(255, max(0, Int((min(1, max(0, component)) * 255).rounded())))
    }
    let red = byte(color.red)
    let green = byte(color.green)
    let blue = byte(color.blue)
    if color.alpha >= 0.999 {
        return .string(String(format: "#%02X%02X%02X", red, green, blue))
    }
    return .object([
        "red": .int(red),
        "green": .int(green),
        "blue": .int(blue),
        "alpha": .double((color.alpha * 1000).rounded() / 1000),
    ])
}

/// One run of a block, as the engine's `_run_format_dict` writes it from TopoText's run.
private func noteBlockRunValue(_ run: TopoText.Note.TextRun) -> (value: Value, text: String) {
    var object: [String: Value] = [:]
    var text: String
    var marker = false
    if let attachment = run.attachment {
        marker = true
        text = attachment.kind.isInline ? (attachment.displayText ?? "") : "[attachment]"
        object["attachmentIdentifier"] = .string(attachment.id.description)
        if let uti = attachment.typeIdentifier {
            object["attachmentUti"] = .string(uti)
        }
        if attachment.kind == .noteLink, let token = attachment.tokenIdentifier {
            object["link"] = .string(token)
        }
    } else {
        marker = run.text.contains("\u{FFFC}")
        text = run.text.replacingOccurrences(of: "\u{FFFC}", with: "[attachment]")
    }
    object["text"] = .string(text)
    if marker {
        object["attachmentMarker"] = true
    }
    if run.isBold {
        object["bold"] = true
    }
    if run.isItalic {
        object["italic"] = true
    }
    if run.isUnderlined {
        object["underlined"] = true
    }
    if run.isStrikethrough {
        object["strikethrough"] = true
    }
    if let link = run.link {
        object["link"] = .string(link)
    }
    if let highlight = run.highlight {
        object["highlight"] = .string(noteHighlightName(highlight))
    }
    if let color = run.color {
        object["color"] = noteColorValue(color)
    }
    switch run.baselinePosition {
    case .superscript:
        object["superscript"] = .int(1)
    case .subscript:
        object["superscript"] = .int(-1)
    case .normal:
        break
    }
    return (.object(object), text)
}

/// A note's paragraphs as blocks, shaped as the engine's `notes_show` shapes them:
/// style, text, runs, layout, and checklist items stamped with their 0-based index
/// (counting empty items, which get no stamp) plus the note and folder identifiers.
/// Empty body paragraphs are not blocks; they count into the next block's `lineBreaksBefore`.
func noteBlocks(
    in content: TopoText.Note.Content,
    identifier: String?,
    folderIdentifier: String?
) -> [Value] {
    var blocks: [Value] = []
    var pendingBreaks = 0
    var checklistIndex = 0
    for paragraph in content.paragraphs {
        let styleName = noteBlockStyleName(paragraph.style.kind)
        var runs: [Value] = []
        var text = ""
        for run in paragraph.runs {
            let built = noteBlockRunValue(run)
            runs.append(built.value)
            text += built.text
        }
        if text.isEmpty && styleName == "body" {
            if !blocks.isEmpty {
                pendingBreaks += 1
            }
            continue
        }
        var block: [String: Value] = [
            "style": .string(styleName),
            "text": .string(text),
            "lineBreaksBefore": .int(blocks.isEmpty ? 0 : pendingBreaks),
            "alignment": .string(noteAlignmentName(paragraph.style.alignment)),
            "indent": .int(paragraph.style.indent),
            "blockQuote": .bool(paragraph.style.isBlockQuote),
        ]
        pendingBreaks = 0
        if styleName == "checklist" {
            block["checked"] = .bool(paragraph.style.isChecked)
            if !text.isEmpty {
                block["index"] = .int(checklistIndex)
                if let identifier {
                    block["identifier"] = .string(identifier)
                }
                if let folderIdentifier {
                    block["folderIdentifier"] = .string(folderIdentifier)
                    block["folder_identifier"] = .string(folderIdentifier)
                }
            }
            checklistIndex += 1
        }
        if !runs.isEmpty {
            block["runs"] = .array(runs)
        }
        blocks.append(.object(block))
    }
    return blocks
}

/// The plain text of one table cell, as the engine's table decode reads it.
func tableCellText(_ content: TopoText.Note.Content) -> String {
    content.paragraphs.map { paragraph in
        paragraph.runs.map { run -> String in
            if let attachment = run.attachment {
                return attachment.kind.isInline ? (attachment.displayText ?? "") : "[attachment]"
            }
            return run.text.replacingOccurrences(of: "\u{FFFC}", with: "[attachment]")
        }.joined()
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A note's decoded tables, in body order: each table attachment's identifier and
/// rows of cell text. A table TopoText could not decode (no rows) is left out,
/// as the engine leaves out a blob it cannot decode.
func noteTableValues(in content: TopoText.Note.Content) -> [Value] {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var values: [Value] = []
    for paragraph in content.paragraphs {
        for run in paragraph.runs {
            guard let attachment = run.attachment,
                attachment.kind == .table,
                seen.insert(attachment.id).inserted,
                let table = attachment.table,
                !table.rows.isEmpty
            else { continue }
            values.append(
                .object([
                    "@id": .string(attachment.id.description),
                    "rows": .array(
                        table.rows.map { row in
                            .array(row.map { .string(tableCellText($0)) })
                        }
                    ),
                    "rowCount": .int(table.rows.count),
                    "columnCount": .int(table.rows.first?.count ?? 0),
                ])
            )
        }
    }
    return values
}

/// The target note and paragraph a Notes link token names, from either stored shape:
/// `applenotes://showNote?identifier=<uuid>[&paragraphID=<uuid>]` or `applenotes:note/<uuid>`.
func parseNoteLinkToken(_ token: String) -> (target: String?, paragraphID: String?) {
    var target: String?
    var paragraphID: String?
    if let components = URLComponents(string: token) {
        for item in components.queryItems ?? [] {
            if item.name == "identifier" {
                target = item.value
            }
            if item.name == "paragraphID" || item.name == "paragraphId" {
                paragraphID = item.value
            }
        }
    }
    if target == nil, let range = token.range(of: ":note/") {
        var path = String(token[range.upperBound...])
        if let query = path.firstIndex(of: "?") {
            path = String(path[..<query])
        }
        target = path.isEmpty ? nil : path.uppercased()
    }
    return (target, paragraphID)
}

/// The links in one note's body, shaped as the engine's `note_links` writes them:
/// inline text links, link cards, and note/section link chips, in body order,
/// each named with the note they were found in. Inline links are included only
/// when `includeInlineLinks` (the engine reads them for one note always, and for
/// a folder or account only when asked to scan bodies).
func noteLinkEntries(
    in content: TopoText.Note.Content,
    noteIdentifier: String,
    includeInlineLinks: Bool
) -> [Value] {
    var entries: [Value] = []
    var seenInline: Set<String> = []
    var seenCards: Set<String> = []
    var seenChips: Set<String> = []
    for paragraph in content.paragraphs {
        for run in paragraph.runs {
            if let attachment = run.attachment {
                switch attachment.kind {
                case .webLink:
                    guard let url = attachment.url?.absoluteString, seenCards.insert(url).inserted else { break }
                    let entry: [String: Value] = [
                        "url": .string(url),
                        "title": .string(attachment.title.flatMap { $0.isEmpty ? nil : $0 } ?? url),
                        "kind": .string("card"),
                        "attachmentIdentifier": .string(attachment.id.description),
                        "noteIdentifier": .string(noteIdentifier),
                    ]
                    entries.append(.object(entry))
                case .noteLink:
                    let token =
                        attachment.tokenIdentifier
                        ?? attachment.linkedNoteID.map { "applenotes://showNote?identifier=\($0.description)" }
                        ?? attachment.url?.absoluteString
                    guard let token else { break }
                    let parsed = parseNoteLinkToken(token)
                    let kind = parsed.paragraphID != nil ? "section" : "note"
                    guard seenChips.insert("\(token)|\(kind)").inserted else { break }
                    let label = attachment.displayText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    var entry: [String: Value] = [
                        "url": .string(token),
                        "title": .string(label.isEmpty ? token : label),
                        "kind": .string(kind),
                        "noteIdentifier": .string(noteIdentifier),
                    ]
                    if let target = parsed.target {
                        entry["targetNote"] = .string(target)
                    }
                    if let paragraphID = parsed.paragraphID {
                        entry["paragraphId"] = .string(paragraphID)
                        if !label.isEmpty {
                            entry["section"] = .string(label)
                        }
                    }
                    entries.append(.object(entry))
                default:
                    break
                }
                continue
            }
            if includeInlineLinks, let link = run.link, seenInline.insert(link).inserted {
                let title = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(
                    .object([
                        "url": .string(link),
                        "title": .string(title.isEmpty ? link : title),
                        "kind": .string("inline"),
                        "noteIdentifier": .string(noteIdentifier),
                    ])
                )
            }
        }
    }
    return entries
}

// MARK: - Attachment images

/// The SHA-256 of data as lowercase hex, as attach and fetch results report it.
func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The largest original the attachment-image reader will read: 8 MiB for an original
/// return, 25 MiB otherwise, capped by what the caller asked for.
func noteImageByteLimit(original: Bool, requested: Int?) -> Int {
    if original {
        return min(requested ?? 8 * 1024 * 1024, 8 * 1024 * 1024)
    }
    return requested ?? 25 * 1024 * 1024
}

/// Writes `data` to `url` atomically, private from the start: the folder is
/// created 0700 and the temp file is chmodded 0600 before it replaces the
/// destination by rename, so the destination never exists with umask
/// permissions — the window a write-then-chmod leaves store files readable
/// by other local accounts. (The template store's pattern.)
func writeAtomicallyPrivate(_ data: Data, to url: URL) throws {
    try JournalStorage.writeAtomicallyPrivate(data, to: url)
}

/// The size of a local store file, or nil when it cannot be stat'ed. Store
/// loaders refuse past a cap instead of loading a damaged or hostile file
/// whole.
func localStoreFileSize(_ url: URL) -> Int? {
    JournalStorage.fileSize(at: url)
}

/// The byte limit `notes_attachment_bytes` applies when the caller asks for none:
/// the Notes engine's `fetch-attachment` default.
let noteAttachmentBytesDefaultLimit = 8 * 1024 * 1024

/// The most bytes `notes_attachment_bytes` will read, as the engine's
/// `fetch-attachment --max-bytes` allows at most.
let noteAttachmentBytesMaximumLimit = 25 * 1024 * 1024

/// Whether a file TopoText found for an attachment is a fallback preview
/// (a drawing's fallback image or a scan's fallback PDF) rather than the
/// attachment's original file under `Media/`. The engine's `fetch-attachment`
/// never substitutes a preview for the original.
func isNoteAttachmentFallback(_ url: URL) -> Bool {
    url.pathComponents.contains { $0 == "FallbackImages" || $0 == "FallbackPDFs" }
}

/// The `notes_attachment_bytes` result: one attachment's original bytes as
/// base64 with its size and SHA-256, in the shape the Notes engine's
/// `fetch-attachment` answers.
func noteAttachmentBytesValue(
    noteIdentifier: String,
    attachmentIdentifier: String,
    kind: String,
    uti: String?,
    filename: String,
    data: Data
) -> Value {
    var object: [String: Value] = [
        "status": .string("ok"),
        "noteIdentifier": .string(noteIdentifier),
        "attachmentIdentifier": .string(attachmentIdentifier),
        "kind": .string(kind),
        "filename": .string(filename),
        "bytes": .int(data.count),
        "sha256": .string(sha256Hex(data)),
        "encoding": .string("base64"),
        "data": .string(data.base64EncodedString()),
        "original": .bool(true),
    ]
    if let uti, !uti.isEmpty {
        object["uti"] = .string(uti)
    }
    return .object(object)
}

/// The MIME type an image's opening bytes name, as the engine's fetch sniffs it, or `nil`.
func sniffImageMimeType(_ data: Data) -> String? {
    func hasPrefix(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
        guard data.count >= offset + bytes.count else { return false }
        return [UInt8](data.dropFirst(offset).prefix(bytes.count)) == bytes
    }
    if hasPrefix([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
    if hasPrefix([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
    if hasPrefix([0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) || hasPrefix([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]) {
        return "image/gif"
    }
    if hasPrefix([0x49, 0x49, 0x2A, 0x00]) || hasPrefix([0x4D, 0x4D, 0x00, 0x2A]) { return "image/tiff" }
    if hasPrefix([0x42, 0x4D]) { return "image/bmp" }
    if hasPrefix([0x52, 0x49, 0x46, 0x46]) && hasPrefix([0x57, 0x45, 0x42, 0x50], at: 8) { return "image/webp" }
    if hasPrefix([0x66, 0x74, 0x79, 0x70], at: 4) {
        let brand = Data(data.dropFirst(8).prefix(4))
        if brand == Data([0x68, 0x65, 0x69, 0x63]) || brand == Data([0x68, 0x65, 0x69, 0x78])
            || brand == Data([0x68, 0x65, 0x76, 0x63])
        {
            return "image/heic"
        }
        if brand == Data([0x6D, 0x69, 0x66, 0x31]) { return "image/heif" }
    }
    if hasPrefix([0x25, 0x50, 0x44, 0x46, 0x2D]) { return "application/pdf" }
    return nil
}

// MARK: - Compose blocks to Markdown

/// Blocks the Markdown renderer refused, worded as the engine words its compose refusals.
struct NoteBlocksError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Whether a JSON value is a boolean (not a number that bridges to one).
private func noteBlocksBool(_ value: Any) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

/// Renders compose blocks (the engine's `notes_create` input) as Markdown for
/// `notes_create_markdown`, following the engine's compose block shapes and refusals
/// (NotesCTL's compose.py, MIT licensed): text blocks by `text` or formatted `runs`,
/// lists and checklists by `items`, link and table blocks, divider, and code fences
/// for consecutive code blocks. A note-link run becomes a Markdown link to the note.
/// Highlight, color, and underline have no Markdown form and are dropped;
/// attachment blocks are refused, as the engine's MCP surface refuses them.
func markdownFromNoteBlocks(_ blocks: [Any]) throws -> String {
    var lines: [String] = []
    var codeLines: [String] = []
    func flushCode() {
        guard !codeLines.isEmpty else { return }
        lines.append("```")
        lines.append(contentsOf: codeLines)
        lines.append("```")
        codeLines = []
    }
    func emit(_ line: String) {
        flushCode()
        lines.append(line)
    }
    var titleCount = 0
    for (index, rawBlock) in blocks.enumerated() {
        if let text = rawBlock as? String {
            emit(text)
            continue
        }
        guard let block = rawBlock as? [String: Any] else {
            throw NoteBlocksError(message: "block \(index): must be an object or a string")
        }
        guard let rawType = block["type"] as? String, !rawType.isEmpty else {
            throw NoteBlocksError(message: "block \(index): 'type' must be a non-empty string")
        }
        let type = ["paragraph": "body", "monospaced": "code"][rawType] ?? rawType
        switch type {
        case "title", "heading", "subheading", "body", "quote", "code":
            let inline = try noteBlockTextInline(block, type: type, index: index)
            if type == "title" {
                titleCount += 1
                guard titleCount == 1 else {
                    throw NoteBlocksError(message: "blocks may contain at most one title block")
                }
                guard index == 0 else {
                    throw NoteBlocksError(message: "a title block must be the first block")
                }
                guard !inline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw NoteBlocksError(message: "block \(index) (title): must contain non-empty text")
                }
                emit("# \(inline)")
            } else if type == "heading" {
                emit("## \(inline)")
            } else if type == "subheading" {
                emit("### \(inline)")
            } else if type == "quote" {
                emit("> \(inline)")
            } else if type == "code" {
                codeLines.append(inline)
            } else {
                emit(inline)
            }
        case "bulleted", "dashed", "numbered":
            let items = try noteBlockItems(block, type: type, index: index)
            for (offset, item) in items.enumerated() {
                let rendered = try noteBlockItemInline(item, index: index)
                emit(type == "numbered" ? "\(offset + 1). \(rendered)" : "- \(rendered)")
            }
        case "checklist":
            let items = try noteBlockItems(block, type: type, index: index)
            let parallel = try noteBlockParallelChecked(block, index: index)
            if parallel != nil, items.contains(where: noteBlockItemHasChecked) {
                throw NoteBlocksError(
                    message: "block \(index) (checklist): use either top-level 'checked' "
                        + "or per-item 'checked', not both"
                )
            }
            for (offset, item) in items.enumerated() {
                if let object = item as? [String: Any], let raw = object["checked"],
                    noteBlocksBool(raw) == nil
                {
                    throw NoteBlocksError(
                        message: "block \(index) (checklist): item \(offset) 'checked' must be a boolean"
                    )
                }
                let rendered = try noteBlockItemInline(
                    item,
                    index: index,
                    label: "block \(index) (checklist): item \(offset)"
                )
                guard !rendered.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" })
                else {
                    throw NoteBlocksError(message: sharedChecklistLineBreakMessage(index: index, itemIndex: offset))
                }
                let isChecked = noteCheckedValue(item: item, parallel: parallel, offset: offset)
                emit(isChecked ? "- [x] \(rendered)" : "- [ ] \(rendered)")
            }
        case "divider":
            emit("---")
        case "link":
            emit(try noteBlockLinkLine(block, index: index))
        case "table":
            let rows = try noteBlockTableRows(block, index: index)
            if !rows.isEmpty {
                let width = rows.map(\.count).max() ?? 0
                if width > 0 {
                    func rowLine(_ row: [String]) -> String {
                        "| "
                            + (row + Array(repeating: "", count: width - row.count))
                            .map {
                                $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
                            }
                            .joined(separator: " | ") + " |"
                    }
                    emit(rowLine(rows[0]))
                    emit("| " + Array(repeating: "---", count: width).joined(separator: " | ") + " |")
                    for row in rows.dropFirst() {
                        emit(rowLine(row))
                    }
                }
            }
        case "attachment":
            throw NoteBlocksError(
                message: "block \(index) (attachment): files can't be added from blocks; "
                    + "create the note, then attach the file to it"
            )
        default:
            throw NoteBlocksError(message: "block \(index): unknown block type '\(rawType)'")
        }
    }
    flushCode()
    return lines.joined(separator: "\n")
}

/// The inline Markdown of a text block: its `text`, or its formatted `runs`.
private func noteBlockTextInline(_ block: [String: Any], type: String, index: Int) throws -> String {
    let hasText = block["text"] != nil
    let hasRuns = block["runs"] != nil
    guard hasText != hasRuns else {
        throw NoteBlocksError(
            message: "block \(index) (\(type)): requires exactly one of 'text' or 'runs'"
        )
    }
    if let runs = block["runs"] as? [Any] {
        return try noteBlockRunsInline(runs, index: index, plain: type == "code")
    }
    guard let text = block["text"] as? String else {
        throw NoteBlocksError(message: "block \(index) (\(type)): 'text' must be a string")
    }
    return text
}

/// The items of a list or checklist block: its `items`, or a single `text` item.
private func noteBlockItems(_ block: [String: Any], type: String, index: Int) throws -> [Any] {
    if block["runs"] != nil {
        throw NoteBlocksError(
            message: "block \(index) (\(type)): rich list content belongs in an item 'runs' array"
        )
    }
    let hasItems = block["items"] != nil
    let hasText = block["text"] != nil
    guard hasItems != hasText else {
        throw NoteBlocksError(
            message: "block \(index) (\(type)): requires exactly one of 'items' or 'text'"
        )
    }
    let items: [Any]
    if let rawItems = block["items"] as? [Any] {
        items = rawItems
    } else if block["items"] != nil {
        throw NoteBlocksError(message: "block \(index) (\(type)): 'items' must be a list")
    } else if let text = block["text"] as? String {
        items = [text]
    } else {
        throw NoteBlocksError(message: "block \(index) (\(type)): 'text' must be a string")
    }
    guard !items.isEmpty else {
        throw NoteBlocksError(message: "block \(index) (\(type)): 'items' must be non-empty")
    }
    return items
}

/// A list/checklist item's inline Markdown, from its `runs` or its `text`.
private func noteBlockItemInline(_ item: Any, index: Int, label: String? = nil) throws -> String {
    let label = label ?? "block \(index): list item"
    if let text = item as? String {
        return text
    }
    guard let object = item as? [String: Any] else {
        throw NoteBlocksError(message: "\(label) must be a string or object")
    }
    if let runs = object["runs"] as? [Any] {
        let rendered = try noteBlockRunsInline(runs, index: index)
        if let text = object["text"] as? String, text != runs.joinedTextForValidation {
            throw NoteBlocksError(message: "\(label): 'text' must equal the concatenated run text")
        }
        return rendered
    }
    guard let text = object["text"] as? String else {
        throw NoteBlocksError(message: "\(label) 'text' must be a string")
    }
    return text
}

private extension Array where Element == Any {
    /// The run texts joined, for the engine's runs-must-match-text check.
    var joinedTextForValidation: String {
        compactMap { ($0 as? [String: Any])?["text"] as? String ?? ($0 as? String) }.joined()
    }
}

/// The parallel `checked` array of a checklist block, validated as booleans.
private func noteBlockParallelChecked(_ block: [String: Any], index: Int) throws -> [Bool]? {
    guard let raw = block["checked"] else { return nil }
    guard let list = raw as? [Any] else {
        throw NoteBlocksError(message: "block \(index) (checklist): 'checked' must be a list of booleans")
    }
    var values: [Bool] = []
    for value in list {
        guard let flag = noteBlocksBool(value) else {
            throw NoteBlocksError(
                message: "block \(index) (checklist): 'checked' must contain only booleans"
            )
        }
        values.append(flag)
    }
    return values
}

/// Whether a checklist item in the items list itself carries `checked`.
private func noteBlockItemHasChecked(_ item: Any) -> Bool {
    (item as? [String: Any])?["checked"] != nil
}

/// A checklist item's checked state: its own `checked`, else the parallel array, else false.
private func noteCheckedValue(item: Any, parallel: [Bool]?, offset: Int) -> Bool {
    if let object = item as? [String: Any], let raw = object["checked"] {
        return noteBlocksBool(raw) ?? false
    }
    if let parallel, offset < parallel.count {
        return parallel[offset]
    }
    return false
}

private func sharedChecklistLineBreakMessage(index: Int, itemIndex: Int) -> String {
    "block \(index) (checklist): item \(itemIndex) cannot contain CR, LF, "
        + "or other line breaks; use a separate item for each row"
}

/// A link block as one Markdown line.
private func noteBlockLinkLine(_ block: [String: Any], index: Int) throws -> String {
    guard let url = block["url"] as? String, !url.isEmpty else {
        throw NoteBlocksError(message: "block \(index) (link): requires a 'url'")
    }
    let linkMode = block["linkMode"] as? String
    let modeAlias = block["mode"] as? String
    if let linkMode, let modeAlias, linkMode != modeAlias {
        throw NoteBlocksError(message: "block \(index) (link): 'linkMode' and 'mode' cannot disagree")
    }
    let mode = linkMode ?? modeAlias
    if let mode, !["rich", "raw", "hyperlink"].contains(mode) {
        throw NoteBlocksError(
            message: "block \(index) (link): linkMode '\(mode)' must be one of rich, raw, hyperlink"
        )
    }
    if mode == "hyperlink" {
        guard let text = block["text"] as? String, !text.isEmpty else {
            throw NoteBlocksError(message: "block \(index) (link): hyperlink mode requires non-empty 'text'")
        }
        return "[\(text)](\(url))"
    }
    return url
}

/// A table block's rows as cell strings, as the engine normalizes them.
private func noteBlockTableRows(_ block: [String: Any], index: Int) throws -> [[String]] {
    guard let rawRows = block["rows"] as? [Any] else {
        throw NoteBlocksError(message: "block \(index) (table): 'rows' must be a list of lists (rows of cells)")
    }
    var rows: [[String]] = []
    for rawRow in rawRows {
        guard let row = rawRow as? [Any] else {
            throw NoteBlocksError(message: "block \(index) (table): 'rows' must be a list of lists (rows of cells)")
        }
        var cells: [String] = []
        for cell in row {
            if cell is [Any] || cell is [String: Any] {
                throw NoteBlocksError(message: "block \(index) (table): cells must be scalar JSON values")
            }
            cells.append(cell is NSNull ? "" : String(describing: cell))
        }
        rows.append(cells)
    }
    return rows
}

/// Inline Markdown for compose runs. With `plain` (code blocks), runs contribute only their text.
private func noteBlockRunsInline(_ runs: [Any], index: Int, plain: Bool = false) throws -> String {
    guard !runs.isEmpty else {
        throw NoteBlocksError(message: "block \(index): 'runs' must be a non-empty list")
    }
    var out = ""
    var sawContent = false
    for rawRun in runs {
        if let text = rawRun as? String {
            out += text
            if !text.isEmpty { sawContent = true }
            continue
        }
        guard let run = rawRun as? [String: Any] else {
            throw NoteBlocksError(message: "block \(index): run must be a string or object")
        }
        if let noteLink = run["noteLink"] as? String {
            guard isNoteUUIDString(noteLink) else {
                throw NoteBlocksError(message: "block \(index): run noteLink must be a note UUID")
            }
            let target = noteLink.uppercased()
            if plain {
                out += target
            } else {
                out += "[\(target)](applenotes://showNote?identifier=\(target))"
            }
            sawContent = true
            continue
        }
        guard let text = run["text"] as? String else {
            throw NoteBlocksError(message: "block \(index): run 'text' must be a string")
        }
        var bold = false
        var italic = false
        var underline = false
        var strikethrough = false
        for flag in ["bold", "italic", "underline", "strikethrough"] {
            guard let raw = run[flag] else { continue }
            guard let value = noteBlocksBool(raw) else {
                throw NoteBlocksError(message: "block \(index): run '\(flag)' must be a boolean")
            }
            switch flag {
            case "bold": bold = value
            case "italic": italic = value
            case "underline": underline = value
            default: strikethrough = value
            }
        }
        _ = underline
        if let highlight = run["highlight"] as? String,
            !["Purple", "Pink", "Orange", "Mint", "Blue"].contains(highlight)
        {
            throw NoteBlocksError(
                message: "block \(index): run highlight '\(highlight)' is invalid; "
                    + "choose from Blue, Mint, Orange, Pink, Purple"
            )
        }
        if let color = run["color"] as? String {
            guard color.count == 7, color.hasPrefix("#"),
                color.dropFirst().allSatisfy(\.isHexDigit)
            else {
                throw NoteBlocksError(message: "block \(index): run color '\(color)' must match #RRGGBB")
            }
        }
        if plain || text.isEmpty {
            out += text
        } else {
            var rendered = text
            if strikethrough {
                rendered = "~~\(rendered)~~"
            }
            if italic {
                rendered = "*\(rendered)*"
            }
            if bold {
                rendered = "**\(rendered)**"
            }
            if let link = run["link"] as? String, !link.isEmpty {
                rendered = "[\(rendered)](\(link))"
            }
            out += rendered
        }
        if !text.isEmpty { sawContent = true }
    }
    guard sawContent else {
        throw NoteBlocksError(message: "block \(index): 'runs' must contain text")
    }
    return out
}

private func isNoteUUIDString(_ text: String) -> Bool {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    let lengths = [8, 4, 4, 4, 12]
    return parts.count == lengths.count
        && zip(parts, lengths).allSatisfy { part, length in
            part.count == length && part.allSatisfy(\.isHexDigit)
        }
}

// MARK: - Drawing SVG

/// Renders decoded PencilKit strokes as SVG, ported from NotesCTL's
/// `drawing_svg.py` (`drawing_to_svg` and `join_svg_documents`):
/// Federico Viticci, MIT licensed (Copyright (c) 2026 Federico Viticci).
/// See THIRD-PARTY-NOTICES.md.
///
/// The stroke box, defaults (a missing width is 1, a missing color channel is
/// 0, a missing alpha is 1), the strokes with fewer than two points skipped,
/// and the 16-unit gap between drawings stacked into one document are the
/// engine's. One formatting difference: the Python interpolates each JSON
/// value's own repr for point coordinates, widths, and color channels, where
/// this formats them with the 3-decimal trimming the Python uses for joined
/// sizes. Values Notes stores survive that rounding unchanged; a hand-built
/// coordinate with more precision (1.23456) prints as 1.235 here.
enum NotesDrawingSVG {
    /// Vertical space between drawings stacked into one SVG document
    /// (the engine's `DRAWING_GAP`).
    static let gap: Double = 16

    /// The engine's `_number`: a finite number, else 0. Booleans are not
    /// numbers here, as they are not colors or widths in a drawing object.
    private static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let double = number.doubleValue
            return double.isFinite ? double : 0
        }
        if let text = value as? String, let double = Double(text) {
            return double.isFinite ? double : 0
        }
        return 0
    }

    /// The engine's `_format`: an integer with no decimal part, else three
    /// decimals with trailing zeros (and a bare dot) trimmed.
    private static func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
            return String(Int64(value))
        }
        var text = String(format: "%.3f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private struct Point {
        var x: Double
        var y: Double
    }

    private struct Stroke {
        var points: [Point]
        var width: Double
        var red: Double
        var green: Double
        var blue: Double
        var alpha: Double
    }

    /// The strokes of one drawing object in the engine's shape, as the bridge
    /// returns them: `strokes` of `points` with `x`/`y`, plus `width` and a
    /// `color` of red/green/blue/alpha. A stroke keeps its points here even
    /// when the engine would not export it (fewer than two); the box and the
    /// paths below skip those, as the engine does.
    private static func strokes(in drawing: [String: Any]) -> [Stroke] {
        guard let rawStrokes = drawing["strokes"] as? [Any] else { return [] }
        return rawStrokes.compactMap { rawStroke in
            guard let stroke = rawStroke as? [String: Any],
                let rawPoints = stroke["points"] as? [Any]
            else { return nil }
            let points = rawPoints.compactMap { rawPoint -> Point? in
                guard let point = rawPoint as? [String: Any] else { return nil }
                return Point(x: number(point["x"]), y: number(point["y"]))
            }
            let color = stroke["color"] as? [String: Any] ?? [:]
            return Stroke(
                points: points,
                width: stroke["width"] == nil ? 1 : number(stroke["width"]),
                red: number(color["red"]),
                green: number(color["green"]),
                blue: number(color["blue"]),
                alpha: color["alpha"] == nil ? 1 : number(color["alpha"])
            )
        }
    }

    /// The integer box covering every exported path plus half its stroke
    /// width, or nil when no path is exported (the engine's `_stroke_box`).
    private static func strokeBox(_ strokes: [Stroke]) -> (x: Int64, y: Int64, width: Int64, height: Int64)? {
        var left = Double.infinity
        var top = Double.infinity
        var right = -Double.infinity
        var bottom = -Double.infinity
        for stroke in strokes where stroke.points.count >= 2 {
            let radius = abs(stroke.width) / 2
            for point in stroke.points {
                left = min(left, point.x - radius)
                top = min(top, point.y - radius)
                right = max(right, point.x + radius)
                bottom = max(bottom, point.y + radius)
            }
        }
        guard left.isFinite, top.isFinite, right.isFinite, bottom.isFinite, left <= right, top <= bottom
        else { return nil }
        let x = floor(left)
        let y = floor(top)
        let width = ceil(right) - x
        let height = ceil(bottom) - y
        // Stored drawing points are not range-checked on the way in, and the
        // Int64 conversions (and the width subtraction) trap past Int64.max:
        // an out-of-range box exports without width/viewBox instead.
        let limit = 9.223_372_036_854_776e18
        guard x >= -limit, x < limit, y >= -limit, y < limit,
            width >= 0, width < limit, height >= 0, height < limit
        else { return nil }
        return (
            Int64(x), Int64(y),
            max(1, Int64(width)),
            max(1, Int64(height))
        )
    }

    /// One drawing object as a standalone SVG document: the root carries the
    /// stroke box's width, height, and viewBox when any path is exported, so
    /// viewers keep the whole drawing visible instead of clipping it.
    static func svg(drawing: [String: Any]) -> String {
        let strokes = strokes(in: drawing)
        var root = "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\""
        if let box = strokeBox(strokes) {
            root +=
                " width=\"\(box.width)\" height=\"\(box.height)\" viewBox=\"\(box.x) \(box.y) \(box.width) \(box.height)\""
        }
        var parts = [root + ">"]
        for stroke in strokes where stroke.points.count >= 2 {
            let path = "M " + stroke.points.map { "\(format($0.x)) \(format($0.y))" }.joined(separator: " L ")
            let color =
                "rgba(\(format(stroke.red)),\(format(stroke.green)),\(format(stroke.blue)),\(format(stroke.alpha)))"
            parts.append(
                "<path d=\"\(path)\" fill=\"none\" stroke=\"\(color)\" "
                    + "stroke-width=\"\(format(stroke.width))\" stroke-linecap=\"round\" "
                    + "stroke-linejoin=\"round\"/>"
            )
        }
        parts.append("</svg>")
        return parts.joined(separator: "\n")
    }

    /// The root width or height of one SVG document, as the engine's regexes
    /// read them from the first `<svg...>` tag (0 when neither is there).
    private static func rootSize(_ document: String, attribute: String) -> Double {
        guard let rootRegex = try? NSRegularExpression(pattern: "<svg\\b[^>]*>"),
            let rootMatch = rootRegex.firstMatch(in: document, range: NSRange(document.startIndex..., in: document)),
            let rootRange = Range(rootMatch.range, in: document)
        else { return 0 }
        let tag = String(document[rootRange])
        guard let regex = try? NSRegularExpression(pattern: "\\s\(attribute)=\"(\\d+(?:\\.\\d+)?)\""),
            let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
            let captured = Range(match.range(at: 1), in: tag)
        else { return 0 }
        return number(String(tag[captured]))
    }

    /// Standalone SVG documents stacked top to bottom, `gap` apart, each kept
    /// intact as a nested svg element with its own size and viewBox (the
    /// engine's `join_svg_documents`). One document is returned unchanged,
    /// and none is "".
    static func joinedSVG(documents: [String]) -> String {
        if documents.count < 2 { return documents.joined() }
        var parts: [String] = []
        var width: Double = 0
        var height: Double = 0
        for (index, document) in documents.enumerated() {
            if index > 0 { height += gap }
            parts.append("<g transform=\"translate(0 \(format(height)))\">\n\(document)\n</g>")
            width = max(width, rootSize(document, attribute: "width"))
            height += rootSize(document, attribute: "height")
        }
        let size = "width=\"\(format(width))\" height=\"\(format(height))\""
        return
            ([
                "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" \(size) "
                    + "viewBox=\"0 0 \(format(width)) \(format(height))\">"
            ] + parts + ["</svg>"]).joined(separator: "\n")
    }
}

// MARK: - Move revision tokens

/// What a dry-run move remembers: the note (by scripting id), the folder it was in,
/// and a hash of its text, so the real move can refuse a note that moved or changed since.
/// The target fields bind a second note a change names (a cross-note section
/// link's target): its scripting id, its folder, and a hash of its text, so the
/// apply can refuse a target that moved or changed since the preview. Tokens
/// minted before they existed decode with them nil.
struct MoveRevision: Equatable, Sendable {
    var note: String
    var folder: String
    var hash: String
    var targetNote: String? = nil
    var targetFolder: String? = nil
    var targetHash: String? = nil
}

/// A move revision token that is not one a dry-run move issued.
struct MoveRevisionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Encodes a move revision as an opaque token a client passes back unchanged.
/// `extras` ride along as extra string fields the decoder here ignores (a
/// change-arguments digest, as a pin token's pinned state rides along).
func encodeMoveRevision(_ revision: MoveRevision, extras: [String: String] = [:]) -> String {
    var object: [String: String] = [
        "v": "1",
        "note": revision.note,
        "folder": revision.folder,
        "hash": revision.hash,
    ]
    if let targetNote = revision.targetNote { object["targetNote"] = targetNote }
    if let targetFolder = revision.targetFolder { object["targetFolder"] = targetFolder }
    if let targetHash = revision.targetHash { object["targetHash"] = targetHash }
    for (key, value) in extras { object[key] = value }
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return data.base64EncodedString()
}

/// Reads a move revision token, or throws the refusal. `what` names the dry run that issues the token
/// ("move" for a move, "append" for a rich append), for the refusal's wording.
func decodeMoveRevision(_ token: String, what: String = "move") throws -> MoveRevision {
    let refusal = MoveRevisionError(
        message: "revisionBefore is not a token from a dry-run \(what); run it with dryRun first"
    )
    guard let data = Data(base64Encoded: token),
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        object["v"] as? String == "1",
        let note = object["note"] as? String, !note.isEmpty,
        let folder = object["folder"] as? String, !folder.isEmpty,
        let hash = object["hash"] as? String, !hash.isEmpty
    else { throw refusal }
    // Target fields are optional: a token minted before they existed, or for a
    // change with no second note, decodes with them nil.
    func targetField(_ key: String) -> String? {
        guard let value = object[key] as? String, !value.isEmpty else { return nil }
        return value
    }
    return MoveRevision(
        note: note,
        folder: folder,
        hash: hash,
        targetNote: targetField("targetNote"),
        targetFolder: targetField("targetFolder"),
        targetHash: targetField("targetHash")
    )
}
