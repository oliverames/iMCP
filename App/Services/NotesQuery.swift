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
    fileSize: (TopoText.Note.Attachment) -> Int?
) -> [Value] {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var values: [Value] = []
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
            object.merge(recognizedTextProperties(of: attachment)) { current, _ in current }
            object.merge(handwritingTextProperties(of: attachment)) { current, _ in current }
            values.append(.object(object))
        }
    }
    return values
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

/// The most characters of an image's recognized text that a tool result carries for one attachment.
let recognizedTextLimit = 4_000

/// The text that Notes recognized in an image or scan, labeled as such, or nothing if there is none.
///
/// This is not note text: Notes finds it by reading the picture, so it can be wrong or incomplete.
/// Notes follows each recognized line with its other readings of that line, indented by a tab;
/// only the first reading is kept. A long text is cut at `limit` characters and flagged
/// with `recognizedTextTruncated`.
func recognizedTextProperties(
    of attachment: TopoText.Note.Attachment,
    limit: Int = recognizedTextLimit
) -> [String: Value] {
    labeledReadings(attachment.recognizedText, key: "recognizedText", limit: limit)
}

/// The text that Notes recognized in handwriting in a drawing (`ZHANDWRITINGSUMMARY`), labeled as such,
/// or nothing if there is none.
///
/// Like `recognizedTextProperties(of:limit:)`, this is not note text and can be wrong or incomplete;
/// it is trimmed, cut at `limit` characters, and flagged with `handwritingTextTruncated`.
/// TopoText's documentation doesn't say whether these summaries carry tab-indented alternate readings;
/// `firstReadings(of:)` leaves text without such lines unchanged, so it is applied either way.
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

/// Recognized text without the alternative readings that Notes stores after each line,
/// on lines that start with a tab, and without surrounding whitespace.
func firstReadings(of recognized: String) -> String {
    recognized.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.hasPrefix("\t") }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The attachments of a note that have recognized or handwriting text, for `notes_read`, in the order they appear.
///
/// Each has the attachment's `@id` (the same one `notes_attachments` lists), its `kind`,
/// and the properties of `recognizedTextProperties(of:limit:)` and `handwritingTextProperties(of:limit:)`.
func imageTextValues(in content: TopoText.Note.Content) -> [Value] {
    var seen: Set<TopoText.Note.Attachment.ID> = []
    var values: [Value] = []
    for paragraph in content.paragraphs {
        for attachment in paragraph.runs.compactMap(\.attachment) {
            guard !attachment.kind.isInline, seen.insert(attachment.id).inserted else { continue }
            let text = recognizedTextProperties(of: attachment)
                .merging(handwritingTextProperties(of: attachment)) { current, _ in current }
            guard !text.isEmpty else { continue }
            var object: [String: Value] = [
                "@id": .string(attachment.id.description),
                "kind": .string(attachment.kind.label),
            ]
            object.merge(text) { current, _ in current }
            values.append(.object(object))
        }
    }
    return values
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
