import Foundation
import SQLite3
import XCTest

// MARK: - Synthetic Notes store builder

/// One run of note text, encoded the way TopoText decodes `ZICNOTEDATA.ZDATA`:
/// an `AttributeRun` carrying a paragraph style, font weight, link, or attachment
/// reference over `text`. Styles use the stored type numbers (0 title, 1 heading,
/// 2 subheading, 4 monospaced, 100 bulleted, 101 dashed, 102 numbered,
/// 103 checklist); see TopoText's `ParagraphStyle.Kind` decoding.
struct NotesFixtureRun {
    var text: String
    var style: Int? = nil
    var indent: Int = 0
    var checked: Bool? = nil
    var weight: Int = 0
    var strike: Bool = false
    var underline: Bool = false
    var link: String? = nil
    var attachmentID: String? = nil
    var attachmentType: String? = nil
}

/// A folder or smart-folder row of the synthetic store.
struct NotesFixtureFolder {
    var primaryKey: Int64
    var identifier: String
    var name: String? = nil
    var parentKey: Int64? = nil
    var ownerKey: Int64 = 1
    var folderType: Int64? = 0
    var smartQueryJSON: String? = nil
    var markedForDeletion: Bool = false
}

/// A note row plus the runs its `ZICNOTEDATA` row encodes.
/// Dates are ordinary `Date`s; the builder stores them in Core Data's
/// reference-date seconds, as TopoText reads them.
struct NotesFixtureNote {
    var primaryKey: Int64
    var identifier: String
    var title: String? = nil
    var fallbackTitle: String? = nil
    var snippet: String? = nil
    var folderKey: Int64? = nil
    var creationDate: Date? = nil
    var modificationDate: Date? = nil
    var pinned: Bool = false
    var locked: Bool = false
    var passwordHint: String? = nil
    var systemPaper: Bool = false
    var markedForDeletion: Bool = false
    var runs: [NotesFixtureRun] = []
}

/// A media row an attachment file hangs off, with the file's bytes.
struct NotesFixtureMedia {
    var primaryKey: Int64
    var identifier: String
    var fileName: String
    var generation: String? = nil
    var fileData: Data? = nil
}

/// An attachment row: a regular `ICAttachment` (`ZTYPEUTI`, `ZNOTE`) or an
/// inline one (`ICInlineAttachment`, `ZTYPEUTI1`, `ZNOTE1`) such as a hashtag
/// or a note link. `tableCells` encodes a plain-text table into
/// `ZMERGEABLEDATA1`; `tableData` instead stores raw bytes verbatim there.
struct NotesFixtureAttachment {
    enum Entity {
        case attachment
        case inline
    }

    var primaryKey: Int64
    var identifier: String
    var noteKey: Int64
    var entity: Entity = .attachment
    var typeUTI: String
    var title: String? = nil
    var altText: String? = nil
    var token: String? = nil
    var urlString: String? = nil
    var summary: String? = nil
    var ocrSummary: String? = nil
    var handwritingSummary: String? = nil
    var markedForDeletion: Bool = false
    var media: NotesFixtureMedia? = nil
    var tableData: Data? = nil
    var tableCells: [[String]]? = nil
    var fallbackImageGeneration: String? = nil
    var fallbackPDFGeneration: String? = nil
    /// Bytes written as the attachment's fallback preview image
    /// (`FallbackImages/<identifier>.png`), where TopoText looks for a
    /// drawing's viewable form. A drawing row with only this file has no
    /// original on disk, only the preview.
    var fallbackImageData: Data? = nil
}

/// The one account of a synthetic store.
struct NotesFixtureAccount {
    var primaryKey: Int64 = 1
    var identifier: String = "11111111-1111-4111-8111-111111111111"
    var name: String? = "iCloud"
}

/// A synthetic Notes folder: a `NoteStore.sqlite` TopoText can open read-only,
/// plus any attachment files under `Media/…`.
///
/// The schema mirrors the current store TopoText 0.4.1 reads (`Z_PRIMARYKEY`,
/// `Z_METADATA`, `ZICCLOUDSYNCINGOBJECT`, `ZICNOTEDATA`), with WAL journaling
/// and checkpoints off, so readers exercise the write-ahead log as they do
/// against the live store. The writer stays open until the fixture goes away;
/// deinitialization closes it and removes the folder.
final class NotesFixtureStore {
    struct Failure: Error {
        let message: String
    }

    /// The database UUID in `Z_METADATA`, and so in every scripting id.
    static let storeUUID = "F17C7D00-0000-4000-8000-000000000001"

    let root: URL
    private var writer: OpaquePointer?

    var database: URL { root.appendingPathComponent("NoteStore.sqlite") }

    private init(root: URL, writer: OpaquePointer?) {
        self.root = root
        self.writer = writer
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }

    /// A service that reads this fixture through the real `NotesService` tools.
    func service() -> NotesService {
        NotesService(notesDirectoryOverride: root)
    }

    /// Closes the writer, checkpointing the log into the main database file.
    func closeWriter() {
        sqlite3_close(writer)
        writer = nil
    }

    /// Builds a store with the given notes, folders, and attachments.
    ///
    /// One account row (pk 1 unless `account` says otherwise) backs every
    /// folder whose owner is not overridden. Note bodies are encoded from
    /// `runs` and gzip-compressed into one `ZICNOTEDATA` row per note.
    /// Attachment files are written under the root-relative `Media/` tree
    /// TopoText searches, and table bytes verbatim when given.
    static func makeStore(
        notes: [NotesFixtureNote],
        folders: [NotesFixtureFolder],
        attachments: [NotesFixtureAttachment] = [],
        account: NotesFixtureAccount = NotesFixtureAccount()
    ) throws -> NotesFixtureStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-notes-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var writer: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("NoteStore.sqlite").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The synthetic Notes database could not be created.")
        }
        let fixture = NotesFixtureStore(root: root, writer: writer)
        do {
            try fixture.execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            try fixture.execute(schemaSQL)
            try fixture.insert(
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZNAME) VALUES (?, 14, ?, ?)",
                [.int(account.primaryKey), .text(account.identifier), .textOrNull(account.name)]
            )
            for folder in folders {
                try fixture.insertFolder(folder)
            }
            var dataRow: Int64 = 0
            for note in notes {
                dataRow += 1
                try fixture.insertNote(note)
                try fixture.insert(
                    "INSERT INTO ZICNOTEDATA (Z_PK, ZNOTE, ZDATA) VALUES (?, ?, ?)",
                    [.int(dataRow), .int(note.primaryKey), .blob(encodeNoteData(note.runs))]
                )
            }
            for attachment in attachments {
                try fixture.insertAttachment(attachment, account: account)
            }
        } catch {
            sqlite3_close(writer)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        return fixture
    }

    // MARK: Rows

    private func insertFolder(_ folder: NotesFixtureFolder) throws {
        try insert(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE2, ZPARENT, ZOWNER,
                ZFOLDERTYPE, ZSMARTFOLDERQUERYJSON, ZMARKEDFORDELETION)
            VALUES (?, 15, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .int(folder.primaryKey), .text(folder.identifier), .textOrNull(folder.name),
                .intOrNull(folder.parentKey), .int(folder.ownerKey), .intOrNull(folder.folderType),
                .textOrNull(folder.smartQueryJSON), .int(folder.markedForDeletion ? 1 : 0),
            ]
        )
    }

    private func insertNote(_ note: NotesFixtureNote) throws {
        try insert(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZFALLBACKTITLE, ZSNIPPET, ZFOLDER,
                ZCREATIONDATE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZISPINNED, ZISPASSWORDPROTECTED,
                ZPASSWORDHINT, ZMARKEDFORDELETION, ZISSYSTEMPAPER)
            VALUES (?, 12, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .int(note.primaryKey), .text(note.identifier), .textOrNull(note.title),
                .textOrNull(note.fallbackTitle), .textOrNull(note.snippet), .intOrNull(note.folderKey),
                .doubleOrNull(note.creationDate), .doubleOrNull(note.creationDate),
                .doubleOrNull(note.modificationDate), .int(note.pinned ? 1 : 0),
                .int(note.locked ? 1 : 0), .textOrNull(note.passwordHint),
                .int(note.markedForDeletion ? 1 : 0),
                .int(note.systemPaper ? 1 : 0),
            ]
        )
    }

    private func insertAttachment(_ attachment: NotesFixtureAttachment, account: NotesFixtureAccount) throws {
        if let media = attachment.media {
            try insert(
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME, ZGENERATION1) VALUES (?, 11, ?, ?, ?)",
                [.int(media.primaryKey), .text(media.identifier), .text(media.fileName), .textOrNull(media.generation)]
            )
            if let data = media.fileData {
                try writeMediaFile(media, data: data, account: account)
            }
        }
        if let fallback = attachment.fallbackImageData {
            try writeFallbackImageFile(attachment, data: fallback, account: account)
        }
        switch attachment.entity {
        case .attachment:
            try insert(
                """
                INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI, ZTITLE, ZURLSTRING,
                    ZSUMMARY, ZOCRSUMMARY, ZHANDWRITINGSUMMARY, ZMERGEABLEDATA1, ZMEDIA, ZNOTE,
                    ZFALLBACKIMAGEGENERATION, ZFALLBACKPDFGENERATION, ZMARKEDFORDELETION)
                VALUES (?, 5, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .int(attachment.primaryKey), .text(attachment.identifier), .text(attachment.typeUTI),
                    .textOrNull(attachment.title), .textOrNull(attachment.urlString),
                    .textOrNull(attachment.summary), .textOrNull(attachment.ocrSummary),
                    .textOrNull(attachment.handwritingSummary),
                    .blobOrNull(attachment.tableData ?? attachment.tableCells.map(encodeTableData)),
                    .intOrNull(attachment.media?.primaryKey), .int(attachment.noteKey),
                    .textOrNull(attachment.fallbackImageGeneration),
                    .textOrNull(attachment.fallbackPDFGeneration),
                    .int(attachment.markedForDeletion ? 1 : 0),
                ]
            )
        case .inline:
            try insert(
                """
                INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI1, ZALTTEXT,
                    ZTOKENCONTENTIDENTIFIER, ZNOTE1, ZMARKEDFORDELETION)
                VALUES (?, 9, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .int(attachment.primaryKey), .text(attachment.identifier), .text(attachment.typeUTI),
                    .textOrNull(attachment.altText), .textOrNull(attachment.token),
                    .int(attachment.noteKey), .int(attachment.markedForDeletion ? 1 : 0),
                ]
            )
        }
    }

    /// Writes a fallback preview image where TopoText finds a drawing's
    /// viewable form: `FallbackImages/<attachment identifier>.png` under the
    /// account folder and at the store root, as `writeMediaFile` writes both.
    private func writeFallbackImageFile(
        _ attachment: NotesFixtureAttachment,
        data: Data,
        account: NotesFixtureAccount
    ) throws {
        let relative = "FallbackImages/\(attachment.identifier).png"
        for base in [root.appendingPathComponent("Accounts/\(account.identifier)"), root] {
            let url = base.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url)
        }
    }

    /// Writes a media file where TopoText looks first: under the account folder.
    private func writeMediaFile(_ media: NotesFixtureMedia, data: Data, account: NotesFixtureAccount) throws {
        let generations = [media.generation, nil].compactMap { $0 }
        let relative =
            generations.isEmpty
            ? "Media/\(media.identifier)/\(media.fileName)"
            : "Media/\(media.identifier)/\(generations[0])"
        let accountRoot = root.appendingPathComponent("Accounts/\(account.identifier)")
        for base in [accountRoot, root] {
            let url =
                generations.isEmpty
                ? base.appendingPathComponent(relative)
                : base.appendingPathComponent(relative).appendingPathComponent(media.fileName)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url)
        }
    }

    // MARK: SQLite plumbing

    private enum Binding {
        case null
        case int(Int64)
        case double(Double)
        case text(String)
        case blob(Data)

        static func textOrNull(_ value: String?) -> Self { value.map(Self.text) ?? .null }
        static func intOrNull(_ value: Int64?) -> Self { value.map(Self.int) ?? .null }
        static func doubleOrNull(_ value: Date?) -> Self {
            value.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null
        }
        static func blobOrNull(_ value: Data?) -> Self { value.map(Self.blob) ?? .null }
    }

    private func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(writer, sql, nil, nil, &message) == SQLITE_OK else {
            defer { sqlite3_free(message) }
            throw Failure(message: message.map { String(cString: $0) } ?? "SQL failed")
        }
    }

    private func insert(_ sql: String, _ bindings: [Binding]) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(writer, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .null: sqlite3_bind_null(statement, index)
            case .int(let value): sqlite3_bind_int64(statement, index, value)
            case .double(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, transient)
            case .blob(let value):
                _ = value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(value.count), transient)
                }
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    /// The current store's tables and columns, as TopoText 0.4.1 reads them,
    /// plus `ZSERVERSHAREDATA`, which iMCP's own shared-note lookup reads.
    private static var schemaSQL: String {
        """
        CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
        INSERT INTO Z_PRIMARYKEY VALUES (5, 'ICAttachment', 0, 0), (15, 'ICFolder', 0, 0), (11, 'ICMedia', 0, 0),
            (12, 'ICNote', 0, 0), (14, 'ICAccount', 0, 0), (9, 'ICInlineAttachment', 0, 0);
        CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB);
        INSERT INTO Z_METADATA VALUES (1, '\(storeUUID)', NULL);
        CREATE TABLE ZICCLOUDSYNCINGOBJECT (
            Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZMARKEDFORDELETION INTEGER,
            ZTITLE1 VARCHAR, ZFALLBACKTITLE VARCHAR, ZSNIPPET VARCHAR, ZWIDGETSNIPPET VARCHAR, ZFOLDER INTEGER, ZCREATIONDATE1 TIMESTAMP,
            ZCREATIONDATE2 TIMESTAMP, ZCREATIONDATE3 TIMESTAMP, ZMODIFICATIONDATE1 TIMESTAMP, ZISPINNED INTEGER,
            ZISPASSWORDPROTECTED INTEGER, ZPASSWORDHINT VARCHAR, ZISSYSTEMPAPER INTEGER,
            ZTITLE2 VARCHAR, ZPARENT INTEGER, ZOWNER INTEGER, ZFOLDERTYPE INTEGER, ZSMARTFOLDERQUERYJSON VARCHAR,
            ZNEEDSINITIALFETCHFROMCLOUD INTEGER, ZNAME VARCHAR, ZSERVERSHAREDATA BLOB,
            ZTYPEUTI VARCHAR, ZTYPEUTI1 VARCHAR, ZALTTEXT VARCHAR, ZTOKENCONTENTIDENTIFIER VARCHAR, ZTITLE VARCHAR,
            ZUSERTITLE VARCHAR, ZURLSTRING VARCHAR, ZSUMMARY VARCHAR, ZOCRSUMMARY VARCHAR, ZHANDWRITINGSUMMARY VARCHAR,
            ZMEDIA INTEGER, ZFILENAME VARCHAR, ZGENERATION1 VARCHAR,
            ZFALLBACKIMAGEGENERATION VARCHAR, ZFALLBACKPDFGENERATION VARCHAR,
            ZMERGEABLEDATA BLOB, ZMERGEABLEDATA1 BLOB, ZNOTE INTEGER, ZNOTE1 INTEGER
        );
        CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZNOTE INTEGER, ZDATA BLOB);
        """
    }
}

// MARK: - Note body encoding

/// A minimal protobuf writer for synthetic note bodies.
private struct FixtureProto {
    private(set) var bytes: [UInt8] = []

    private mutating func varint(_ value: UInt64) {
        var rest = value
        while rest >= 0x80 {
            bytes.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }

    private mutating func key(_ field: Int, wireType: Int) {
        varint(UInt64(field << 3 | wireType))
    }

    mutating func int(_ field: Int, _ value: Int) {
        key(field, wireType: 0)
        varint(UInt64(bitPattern: Int64(value)))
    }

    mutating func bytes(_ field: Int, _ value: [UInt8]) {
        key(field, wireType: 2)
        varint(UInt64(value.count))
        bytes += value
    }

    mutating func string(_ field: Int, _ value: String) {
        bytes(field, Array(value.utf8))
    }

    mutating func message(_ field: Int, _ value: FixtureProto) {
        bytes(field, value.bytes)
    }
}

/// Encodes runs as the gzip-compressed contents of a `ZICNOTEDATA.ZDATA` row:
/// root `[2]` → document `[3]` → note ([2] text, [5] attribute runs).
private func encodeNoteData(_ runs: [NotesFixtureRun]) -> Data {
    var document = FixtureProto()
    document.int(2, 0)
    document.message(3, noteMessageProto(runs))
    var root = FixtureProto()
    root.message(2, document)
    return gzippedFixtureData(root.bytes)
}

/// The `Note` message for runs: joined text [2] and attribute runs [5].
/// Table cells hold the same message, so one encoder serves both.
private func noteMessageProto(_ runs: [NotesFixtureRun]) -> FixtureProto {
    var checklistCounter = 0
    func checklistID() -> [UInt8] {
        checklistCounter += 1
        var id = [UInt8](repeating: 0x77, count: 16)
        id[15] = UInt8(checklistCounter)
        return id
    }
    var note = FixtureProto()
    note.string(2, runs.map(\.text).joined())
    for run in runs {
        var attributes = FixtureProto()
        attributes.int(1, run.text.utf16.count)
        if run.style != nil || run.indent > 0 || run.checked != nil {
            var style = FixtureProto()
            if let styleType = run.style { style.int(1, styleType) }
            if run.indent > 0 { style.int(4, run.indent) }
            if let checked = run.checked {
                var checklist = FixtureProto()
                checklist.bytes(1, checklistID())
                checklist.int(2, checked ? 1 : 0)
                style.message(5, checklist)
            }
            attributes.message(2, style)
        }
        var font = FixtureProto()
        font.string(1, "Helvetica")
        font.floatBits(2, 12)
        attributes.message(3, font)
        if run.weight != 0 { attributes.int(5, run.weight) }
        if run.underline { attributes.int(6, 1) }
        if run.strike { attributes.int(7, 1) }
        if let link = run.link { attributes.string(9, link) }
        if let attachmentID = run.attachmentID, let attachmentType = run.attachmentType {
            var info = FixtureProto()
            info.string(1, attachmentID)
            info.string(2, attachmentType)
            attributes.message(12, info)
        }
        note.message(5, attributes)
    }
    return note
}

/// Encodes plain-text cells as a table attachment's `ZMERGEABLEDATA1`:
/// the CRDT object list TopoText's `TableDocument` decodes — ordered row and
/// column sets of UUIDs, and a column→row dictionary of cell `Note`s.
/// UUIDs are counter bytes, so the payload is deterministic. Empty cells
/// are left out of the dictionary, as Notes leaves them.
private func encodeTableData(_ cells: [[String]]) -> Data {
    guard let columnCount = cells.first?.count, columnCount > 0, !cells.isEmpty else { return Data() }
    let rowCount = cells.count
    var uuids: [[UInt8]] = []
    func newUUIDIndex() -> Int {
        let n = uuids.count + 1
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[12] = UInt8(n >> 24)
        bytes[13] = UInt8(n >> 16 & 0xFF)
        bytes[14] = UInt8(n >> 8 & 0xFF)
        bytes[15] = UInt8(n & 0xFF)
        uuids.append(bytes)
        return uuids.count - 1
    }
    var objects: [FixtureProto] = []
    func addObject(_ object: FixtureProto) -> Int {
        objects.append(object)
        return objects.count - 1
    }
    func objectID(_ index: Int) -> FixtureProto {
        var ref = FixtureProto()
        ref.int(6, index)
        return ref
    }
    // One `com.apple.CRDT.NSUUID` object: custom map [13] whose UUIDIndex entry [3]
    // names the side-list index in its value's field 2.
    func uuidObject(_ uuidIndex: Int) -> Int {
        var value = FixtureProto()
        value.int(2, uuidIndex)
        var entry = FixtureProto()
        entry.int(1, 0)
        entry.message(2, value)
        var map = FixtureProto()
        map.int(1, 0)
        map.message(3, entry)
        var object = FixtureProto()
        object.message(13, map)
        return addObject(object)
    }
    // An ordered set [16]: ordering [1] lists each position's UUID bytes [2]
    // and maps ordering UUID → element UUID [contents 2]; elements [2] keep
    // every position alive.
    func orderedSet(count: Int) -> (object: Int, elements: [Int]) {
        let ordering = (0 ..< count).map { _ in newUUIDIndex() }
        let elements = (0 ..< count).map { _ in newUUIDIndex() }
        var array = FixtureProto()
        for (position, uuidIndex) in ordering.enumerated() {
            var attachment = FixtureProto()
            attachment.int(1, position)
            attachment.bytes(2, uuids[uuidIndex])
            array.message(2, attachment)
        }
        var contents = FixtureProto()
        for index in 0 ..< count {
            var element = FixtureProto()
            element.message(1, objectID(uuidObject(ordering[index])))
            element.message(2, objectID(uuidObject(elements[index])))
            contents.message(1, element)
        }
        var orderingMessage = FixtureProto()
        orderingMessage.message(1, array)
        orderingMessage.message(2, contents)
        var alive = FixtureProto()
        for index in 0 ..< count {
            var element = FixtureProto()
            element.message(1, objectID(uuidObject(ordering[index])))
            alive.message(1, element)
        }
        var set = FixtureProto()
        set.message(1, orderingMessage)
        set.message(2, alive)
        var object = FixtureProto()
        object.message(16, set)
        return (addObject(object), elements)
    }

    let (rowsObject, rowElements) = orderedSet(count: rowCount)
    let (columnsObject, columnElements) = orderedSet(count: columnCount)

    var columnsDictionary = FixtureProto()
    for column in 0 ..< columnCount {
        var rowsDictionary = FixtureProto()
        for row in 0 ..< rowCount where !cells[row][column].isEmpty {
            var cell = FixtureProto()
            cell.message(10, noteMessageProto([NotesFixtureRun(text: cells[row][column])]))
            var element = FixtureProto()
            element.message(1, objectID(uuidObject(rowElements[row])))
            element.message(2, objectID(addObject(cell)))
            rowsDictionary.message(1, element)
        }
        var rows = FixtureProto()
        rows.message(6, rowsDictionary)
        var element = FixtureProto()
        element.message(1, objectID(uuidObject(columnElements[column])))
        element.message(2, objectID(addObject(rows)))
        columnsDictionary.message(1, element)
    }
    var cellColumns = FixtureProto()
    cellColumns.message(6, columnsDictionary)
    let cellColumnsObject = addObject(cellColumns)

    let keyIndexes = ["UUIDIndex": 0, "crRows": 1, "crColumns": 2, "cellColumns": 3]
    var tableMap = FixtureProto()
    tableMap.int(1, 1)
    for (name, index) in [("crRows", rowsObject), ("crColumns", columnsObject), ("cellColumns", cellColumnsObject)] {
        var entry = FixtureProto()
        entry.int(1, keyIndexes[name]!)
        entry.message(2, objectID(index))
        tableMap.message(3, entry)
    }
    var table = FixtureProto()
    table.message(13, tableMap)
    _ = addObject(table)

    var objectData = FixtureProto()
    for object in objects { objectData.message(3, object) }
    for name in ["UUIDIndex", "crRows", "crColumns", "cellColumns"] { objectData.string(4, name) }
    for type in ["com.apple.CRDT.NSUUID", "com.apple.notes.ICTable"] { objectData.string(5, type) }
    for uuid in uuids { objectData.bytes(6, uuid) }
    var wrapped = FixtureProto()
    wrapped.int(2, 0)
    wrapped.message(3, objectData)
    var root = FixtureProto()
    root.message(2, wrapped)
    return gzippedFixtureData(root.bytes)
}

private extension FixtureProto {
    mutating func floatBits(_ field: Int, _ value: Float) {
        key(field, wireType: 5)
        let bits = value.bitPattern
        bytes += [UInt8(bits & 0xFF), UInt8(bits >> 8 & 0xFF), UInt8(bits >> 16 & 0xFF), UInt8(bits >> 24)]
    }
}

/// Gzip as the Notes reader accepts it: a plain header, raw deflate from
/// Foundation's zlib, then the CRC-32 and input size TopoText verifies.
private func gzippedFixtureData(_ bytes: [UInt8]) -> Data {
    var output = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 19])
    let raw = Data(bytes)
    if raw.isEmpty {
        output.append(Data([0x03, 0x00]))
    } else {
        output.append(try! (raw as NSData).compressed(using: .zlib) as Data)
    }
    for value in [crc32Fixture(bytes), UInt32(truncatingIfNeeded: bytes.count)] {
        output.append(contentsOf: (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }
    return output
}

private func crc32Fixture(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0 ..< 8 {
            crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
        }
    }
    return crc ^ 0xFFFF_FFFF
}

// MARK: - Integration tests over the fixture

/// The read tools end to end over a synthetic store: structured fetch,
/// block reads, recent-changes paging, and link listing, through the real
/// `NotesService` with the fixture as its root.
final class NotesFixtureIntegrationTests: XCTestCase {
    private var fixture: NotesFixtureStore!
    private var service: NotesService!

    static let groceriesID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAA1"
    static let pieID = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBB2"
    static let tripID = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCC3"
    static let trashedID = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDD4"
    static let imageID = "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF"
    static let recipesFolderID = "22222222-2222-4222-8222-222222222222"

    override func setUpWithError() throws {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso)!
        }
        fixture = try NotesFixtureStore.makeStore(
            notes: [
                NotesFixtureNote(
                    primaryKey: 20,
                    identifier: Self.groceriesID,
                    title: "Groceries",
                    snippet: "Milk and eggs",
                    folderKey: 2,
                    creationDate: date("2026-01-01T09:00:00Z"),
                    modificationDate: date("2026-01-10T09:00:00Z"),
                    pinned: true,
                    runs: [
                        NotesFixtureRun(text: "Groceries\n", style: 0),
                        NotesFixtureRun(text: "Milk\n", style: 103, checked: true),
                        NotesFixtureRun(text: "Eggs\n", style: 103, checked: false),
                        NotesFixtureRun(text: "the "),
                        NotesFixtureRun(text: "apple pie", link: "https://example.com/pie"),
                        NotesFixtureRun(text: " recipe\n"),
                        NotesFixtureRun(
                            text: "\u{FFFC}",
                            attachmentID: "34343434-3434-4343-8343-343434343434",
                            attachmentType: "com.apple.notes.inlinetextattachment.link"
                        ),
                        NotesFixtureRun(text: "\n"),
                        NotesFixtureRun(
                            text: "\u{FFFC}",
                            attachmentID: Self.imageID,
                            attachmentType: "public.jpeg"
                        ),
                        NotesFixtureRun(text: "\n"),
                    ]
                ),
                NotesFixtureNote(
                    primaryKey: 21,
                    identifier: Self.pieID,
                    title: "Apple pie",
                    folderKey: 5,
                    creationDate: date("2026-01-02T09:00:00Z"),
                    modificationDate: date("2026-01-11T09:00:00Z"),
                    runs: [
                        NotesFixtureRun(text: "Apple pie\n", style: 0),
                        NotesFixtureRun(text: "Preheat the oven\nBramley apples"),
                    ]
                ),
                NotesFixtureNote(
                    primaryKey: 22,
                    identifier: Self.tripID,
                    title: "Trip plan",
                    folderKey: 2,
                    creationDate: date("2026-01-03T09:00:00Z"),
                    modificationDate: date("2026-01-12T09:00:00Z"),
                    runs: [
                        NotesFixtureRun(text: "Trip plan\n", style: 0),
                        NotesFixtureRun(text: "Pack bags\n", style: 103, checked: false),
                        NotesFixtureRun(text: "Book the hotel in Lisbon\n"),
                        NotesFixtureRun(
                            text: "\u{FFFC}",
                            attachmentID: "78787878-7878-4787-8787-787878787878",
                            attachmentType: "com.apple.notes.table"
                        ),
                        NotesFixtureRun(text: "\n"),
                    ]
                ),
                NotesFixtureNote(
                    primaryKey: 23,
                    identifier: Self.trashedID,
                    title: "Old draft",
                    folderKey: 3,
                    creationDate: date("2026-01-04T09:00:00Z"),
                    modificationDate: date("2026-01-13T09:00:00Z"),
                    runs: [NotesFixtureRun(text: "Old draft\nSomething stale")]
                ),
            ],
            folders: [
                NotesFixtureFolder(primaryKey: 2, identifier: "DefaultFolder-CloudKit", name: "Notes"),
                NotesFixtureFolder(primaryKey: 3, identifier: "TrashFolder-CloudKit", folderType: 1),
                NotesFixtureFolder(primaryKey: 4, identifier: Self.recipesFolderID, name: "Recipes"),
                NotesFixtureFolder(
                    primaryKey: 5,
                    identifier: "33333333-3333-4333-8333-333333333333",
                    name: "Desserts",
                    parentKey: 4
                ),
                // A smart folder whose stored tag rule translates to a Boolean
                // query, and one whose mention filter has no Boolean
                // equivalent (so its smart count must come back null).
                NotesFixtureFolder(
                    primaryKey: 6,
                    identifier: "66666666-6666-4666-8666-666666666666",
                    name: "Groceries tagged",
                    folderType: 2,
                    smartQueryJSON: #"{"type":{"and":[{"deleted":false},{"tag":"groceries"}]},"entity":"note"}"#
                ),
                NotesFixtureFolder(
                    primaryKey: 7,
                    identifier: "77777777-7777-4777-8777-777777777777",
                    name: "Mentioned",
                    folderType: 2,
                    smartQueryJSON: #"{"type":{"mention":true},"entity":"note"}"#
                ),
            ],
            attachments: [
                NotesFixtureAttachment(
                    primaryKey: 31,
                    identifier: Self.imageID,
                    noteKey: 20,
                    typeUTI: "public.jpeg",
                    title: "Photo.jpeg",
                    ocrSummary: "Receipt total 42",
                    media: NotesFixtureMedia(
                        primaryKey: 30,
                        identifier: "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEE4",
                        fileName: "IMG_0001.jpeg",
                        generation: "GEN-1",
                        fileData: Data([0xFF, 0xD8, 0xFF, 0x00, 0x01, 0x02, 0x03])
                    )
                ),
                NotesFixtureAttachment(
                    primaryKey: 32,
                    identifier: "12121212-1212-4121-8121-121212121212",
                    noteKey: 20,
                    entity: .inline,
                    typeUTI: "com.apple.notes.inlinetextattachment.hashtag",
                    altText: "#groceries"
                ),
                NotesFixtureAttachment(
                    primaryKey: 33,
                    identifier: "34343434-3434-4343-8343-343434343434",
                    noteKey: 20,
                    entity: .inline,
                    typeUTI: "com.apple.notes.inlinetextattachment.link",
                    altText: "Apple pie",
                    token: "applenotes:note/\(Self.pieID.lowercased())"
                ),
                NotesFixtureAttachment(
                    primaryKey: 34,
                    identifier: "56565656-5656-4565-8565-565656565656",
                    noteKey: 22,
                    entity: .inline,
                    typeUTI: "com.apple.notes.inlinetextattachment.hashtag",
                    altText: "#travel"
                ),
                NotesFixtureAttachment(
                    primaryKey: 35,
                    identifier: "78787878-7878-4787-8787-787878787878",
                    noteKey: 22,
                    typeUTI: "com.apple.notes.table",
                    tableCells: [["Item", "Qty"], ["Milk", "1"], ["Eggs", "12"]]
                ),
            ]
        )
        service = fixture.service()
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testStructuredFetchByTagChecklistAndFolder() async throws {
        let tagged = try await call("notes_fetch", ["structuredQuery": "tag:groceries AND checklist:open"])
        XCTAssertEqual(resultIDs(tagged), [Self.groceriesID])
        let rows = try XCTUnwrap(tagged.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(rows.first?.objectValue?["name"], "Groceries")
        XCTAssertEqual(rows.first?.objectValue?["keywords"]?.arrayValue, [.string("#groceries")])
        // The fixture's own rows translate the UUID to its scripting id.
        XCTAssertEqual(
            rows.first?.objectValue?["scriptIdentifier"],
            .string("x-coredata://\(NotesFixtureStore.storeUUID)/ICNote/p20")
        )

        let byFolder = try await call("notes_fetch", ["structuredQuery": "folder:Desserts"])
        XCTAssertEqual(resultIDs(byFolder), [Self.pieID])

        let pinned = try await call("notes_fetch", ["structuredQuery": "pinned"])
        XCTAssertEqual(resultIDs(pinned), [Self.groceriesID])
    }

    func testReadBlocksKeepsChecklistState() async throws {
        let result = try await call("notes_read", ["id": .string(Self.groceriesID), "format": "blocks"])
        XCTAssertEqual(result.objectValue?["checklistTotal"], .int(2))
        XCTAssertEqual(result.objectValue?["checklistDone"], .int(1))
        let markdown = try XCTUnwrap(result.objectValue?["markdown"]?.stringValue)
        XCTAssertTrue(markdown.contains("- [x] Milk"), markdown)
        XCTAssertTrue(markdown.contains("- [ ] Eggs"), markdown)
        let blocks = try XCTUnwrap(result.objectValue?["blocks"]?.arrayValue)
        let checklist = blocks.compactMap { $0.objectValue }.filter { $0["style"] == .string("checklist") }
        XCTAssertEqual(checklist.map { $0["index"] ?? .null }, [.int(0), .int(1)])
        XCTAssertEqual(checklist.map { $0["checked"] ?? .null }, [.bool(true), .bool(false)])
        XCTAssertEqual(checklist.map { $0["text"] ?? .null }, [.string("Milk"), .string("Eggs")])
    }

    func testRecentChangesPagesOldestFirstAndSkipsRecentlyDeleted() async throws {
        let first = try await call("notes_recent_changes", ["changedAfter": "start", "limit": 2])
        XCTAssertEqual(resultIDs(first), [Self.groceriesID, Self.pieID])
        let cursor = try XCTUnwrap(
            first.objectValue?["itemListElement"]?.arrayValue?.last?.objectValue?["changeCursor"]?.stringValue
        )
        let second = try await call(
            "notes_recent_changes",
            ["changedAfter": .string(cursor), "limit": 2]
        )
        // The trashed note changed last of all, but Recently Deleted is left out.
        XCTAssertEqual(resultIDs(second), [Self.tripID])
    }

    func testListLinksResolvesNoteAndInlineLinks() async throws {
        let result = try await call("notes_list_links", ["id": .string(Self.groceriesID)])
        let links = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        let byKind: [String: [String: Value]] = Dictionary(
            links.compactMap { link in link.objectValue.map { ($0["kind"]?.stringValue ?? "", $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(byKind["note"]?["targetNote"], .string(Self.pieID))
        XCTAssertEqual(byKind["note"]?["title"], "Apple pie")
        XCTAssertEqual(byKind["inline"]?["url"], "https://example.com/pie")
        XCTAssertEqual(byKind["note"]?["noteTitle"], "Groceries")
    }

    func testListTablesDecodesSeededCells() async throws {
        let result = try await call("notes_list_tables", ["id": .string(Self.tripID)])
        let tables = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(tables.count, 1)
        let table = try XCTUnwrap(tables.first?.objectValue)
        XCTAssertEqual(table["rowCount"], .int(3))
        XCTAssertEqual(table["columnCount"], .int(2))
        XCTAssertEqual(
            table["rows"]?.arrayValue,
            [
                [.string("Item"), .string("Qty")],
                [.string("Milk"), .string("1")],
                [.string("Eggs"), .string("12")],
            ].map(Value.array)
        )
    }

    func testAttachmentsListTheSeededImage() async throws {
        let result = try await call("notes_attachments", ["id": .string(Self.groceriesID)])
        let attachments = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertTrue(
            attachments.contains { $0.objectValue?["@id"] == .string(Self.imageID) },
            "attachments: \(attachments)"
        )
    }

    // MARK: Workspace reads over the fixture

    /// The fixture's active notes in modified-descending order, with the
    /// dates the builder stored them under.
    private var modifiedByID: [String: String] {
        [
            Self.groceriesID: "2026-01-10",
            Self.pieID: "2026-01-11",
            Self.tripID: "2026-01-12",
        ]
    }

    private func workspaceIDs(_ result: Value) -> [String] {
        (result.objectValue?["items"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["identifier"]?.stringValue
        }
    }

    func testWorkspaceBootstrapCountsFoldersTagsAndActivity() async throws {
        let result = try await call("notes_query_workspace", ["operation": "bootstrap"])
        let accounts = try XCTUnwrap(result.objectValue?["accounts"]?.arrayValue)
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts.first?.objectValue?["identifier"], .string("11111111-1111-4111-8111-111111111111"))
        XCTAssertEqual(accounts.first?.objectValue?["name"], .string("iCloud"))

        let folders = try XCTUnwrap(result.objectValue?["folders"]?.arrayValue?.compactMap(\.objectValue))
        func folder(_ pk: Int) -> [String: Value]? {
            folders.first { $0["id"] == .int(pk) }
        }
        let notes = try XCTUnwrap(folder(2))
        XCTAssertEqual(notes["identifier"], .string("DefaultFolder-CloudKit"))
        XCTAssertEqual(notes["name"], .string("Notes"))
        XCTAssertEqual(notes["kind"], .string("folder"))
        XCTAssertEqual(notes["parentId"], .null)
        XCTAssertEqual(notes["accountIdentifier"], .string("11111111-1111-4111-8111-111111111111"))
        XCTAssertEqual(notes["noteCount"], .int(2))
        XCTAssertEqual(notes["path"], .string("Notes"))
        XCTAssertEqual(notes["isShared"], .bool(false))

        let desserts = try XCTUnwrap(folder(5))
        XCTAssertEqual(desserts["name"], .string("Desserts"))
        XCTAssertEqual(desserts["parentId"], .int(4))
        XCTAssertEqual(desserts["parent"], .string("Recipes"))
        XCTAssertEqual(desserts["path"], .string("Recipes/Desserts"))
        XCTAssertEqual(desserts["noteCount"], .int(1))

        let smart = try XCTUnwrap(folder(6))
        XCTAssertEqual(smart["name"], .string("Groceries tagged"))
        XCTAssertEqual(smart["kind"], .string("smartFolder"))
        XCTAssertEqual(smart["folderType"], .int(2))
        XCTAssertEqual(smart["noteCount"], .null)
        XCTAssertEqual(smart["match"], .string("all"))
        XCTAssertEqual(smart["smartQuery"]?.objectValue?["entity"], .string("note"))

        let counts = try XCTUnwrap(result.objectValue?["counts"]?.objectValue)
        XCTAssertEqual(counts["all"], .int(3))
        XCTAssertEqual(counts["pinned"], .int(1))
        XCTAssertEqual(counts["checklists"], .int(2))
        XCTAssertEqual(counts["attachments"], .int(2))
        XCTAssertEqual(counts["locked"], .int(0))
        XCTAssertEqual(counts["deleted"], .int(1))
        XCTAssertEqual(counts["shared"], .int(0))
        XCTAssertEqual(counts["quick"], .int(0))
        // Today and this week count the fixture's January modifications
        // only when the run date is inside those windows.
        let todayStart = Calendar.current.startOfDay(for: Date())
        let weekStart = Calendar.current.date(byAdding: .day, value: -6, to: todayStart)!
        let januaryDates = ["2026-01-10", "2026-01-11", "2026-01-12"].compactMap {
            ISO8601DateFormatter().date(from: "\($0)T09:00:00Z")
        }
        XCTAssertEqual(counts["today"], .int(januaryDates.filter { $0 >= todayStart }.count))
        XCTAssertEqual(counts["week"], .int(januaryDates.filter { $0 >= weekStart }.count))

        let tags = try XCTUnwrap(result.objectValue?["tags"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(tags.first?["name"], .string("groceries"))
        XCTAssertEqual(tags.first?["count"], .int(1))

        let activity = try XCTUnwrap(result.objectValue?["activity"]?.objectValue)
        let start = try XCTUnwrap(activity["start"]?.stringValue)
        let end = try XCTUnwrap(activity["end"]?.stringValue)
        XCTAssertEqual(end, workspaceDayString(Date()))
        let created = try XCTUnwrap(activity["created"]?.arrayValue).compactMap(\.intValue)
        let modified = try XCTUnwrap(activity["modified"]?.arrayValue).compactMap(\.intValue)
        XCTAssertEqual(created.count, modified.count)
        XCTAssertGreaterThanOrEqual(created.count, 365)
        func inGrid(_ days: [String]) -> Int {
            days.filter { $0 >= start && $0 <= end }.count
        }
        // The trashed note (created and modified 2026-01-13/14 in the
        // fixture's sibling rows) is not an active candidate.
        XCTAssertEqual(created.reduce(0, +), inGrid(["2026-01-01", "2026-01-02", "2026-01-03"]))
        XCTAssertEqual(modified.reduce(0, +), inGrid(["2026-01-10", "2026-01-11", "2026-01-12"]))
    }

    func testWorkspaceListViewsAndPaging() async throws {
        func list(_ arguments: [String: Value]) async throws -> Value {
            var arguments = arguments
            arguments["operation"] = .string("list")
            return try await call("notes_query_workspace", arguments)
        }
        func expectIDs(_ arguments: [String: Value], _ expected: [String], asSet: Bool = false) async throws {
            let result = try await list(arguments)
            let ids = workspaceIDs(result)
            if asSet {
                XCTAssertEqual(Set(ids), Set(expected), "\(arguments)")
            } else {
                XCTAssertEqual(ids, expected, "\(arguments)")
            }
        }
        try await expectIDs(["view": "all"], [Self.tripID, Self.pieID, Self.groceriesID])
        try await expectIDs(["view": "all", "sort": "title"], [Self.pieID, Self.groceriesID, Self.tripID])
        try await expectIDs(["view": "pinned"], [Self.groceriesID])
        try await expectIDs(["view": "checklists"], [Self.groceriesID, Self.tripID], asSet: true)
        try await expectIDs(["view": "attachments"], [Self.groceriesID, Self.tripID], asSet: true)
        try await expectIDs(["view": "folder", "folderId": 2], [Self.tripID, Self.groceriesID])
        try await expectIDs(["view": "folder", "folderId": 5], [Self.pieID])
        try await expectIDs(["view": "tag", "tag": "groceries"], [Self.groceriesID])
        try await expectIDs(["view": "tag", "tag": "#groceries"], [Self.groceriesID])
        try await expectIDs(["view": "search", "query": "Lisbon"], [Self.tripID])
        try await expectIDs(["view": "day", "day": "2026-01-11", "field": "modified"], [Self.pieID])
        try await expectIDs(["view": "day", "day": "2026-01-02", "field": "created"], [Self.pieID])
        try await expectIDs(["view": "locked"], [])

        let deleted = try await list(["view": "deleted"])
        XCTAssertEqual(workspaceIDs(deleted), [Self.trashedID])
        XCTAssertEqual(deleted.objectValue?["items"]?.arrayValue?.first?.objectValue?["deleted"], .bool(true))

        // Today and week are the modified-date windows ending at the run
        // date, applied to the fixture's January dates.
        let todayStart = Calendar.current.startOfDay(for: Date())
        let weekStart = Calendar.current.date(byAdding: .day, value: -6, to: todayStart)!
        func expected(since: Date) -> [String] {
            modifiedByID
                .filter { (ISO8601DateFormatter().date(from: "\($0.value)T09:00:00Z") ?? .distantPast) >= since }
                .sorted { $0.value > $1.value }
                .map(\.key)
        }
        try await expectIDs(["view": "today"], expected(since: todayStart))
        try await expectIDs(["view": "week"], expected(since: weekStart))

        let firstPage = try await list(["view": "all", "limit": 2])
        XCTAssertEqual(workspaceIDs(firstPage), [Self.tripID, Self.pieID])
        let cursor = try XCTUnwrap(firstPage.objectValue?["nextCursor"]?.stringValue)
        let secondPage = try await list(["view": "all", "limit": 2, "cursor": .string(cursor)])
        XCTAssertEqual(workspaceIDs(secondPage), [Self.groceriesID])
        XCTAssertEqual(secondPage.objectValue?["nextCursor"], .null)

        // A smart view over a regular folder, and an unknown folder id, refuse.
        do {
            _ = try await list(["view": "smart", "folderId": 2])
            XCTFail("a regular folder is not a smart folder")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not a smart folder"), "\(error)")
        }
        do {
            _ = try await list(["view": "folder", "folderId": 999])
            XCTFail("folder 999 does not exist")
        } catch {
            XCTAssertTrue(String(describing: error).contains("No folder has id 999"), "\(error)")
        }
    }

    func testWorkspaceSmartCountsAndSmartList() async throws {
        let counts = try await call("notes_query_workspace", ["operation": "smartCounts"])
        let items = try XCTUnwrap(counts.objectValue?["items"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(items.count, 2)
        // The tag rule translates through the stored query and counts the
        // one tagged note; the mention rule has no Boolean equivalent, so
        // its count is null rather than a guess.
        XCTAssertEqual(items.first?["folderId"], .int(6))
        XCTAssertEqual(items.first?["count"], .int(1))
        XCTAssertEqual(items.last?["folderId"], .int(7))
        XCTAssertEqual(items.last?["count"], .null)

        let list = try await call(
            "notes_query_workspace",
            ["operation": "list", "view": "smart", "folderId": .int(6)]
        )
        XCTAssertEqual(workspaceIDs(list), [Self.groceriesID])
        XCTAssertEqual(list.objectValue?["query"], .string(#"account:"iCloud" AND tag:"groceries""#))
        let coverage = try XCTUnwrap(list.objectValue?["coverage"]?.objectValue)
        XCTAssertEqual(coverage["returnedNotes"], .int(1))
        XCTAssertEqual(coverage["stopReason"], .string("complete"))
    }

    func testWorkspaceDetailAndMentions() async throws {
        let detail = try await call(
            "notes_query_workspace",
            ["operation": "detail", "identifier": .string(Self.groceriesID)]
        )
        XCTAssertEqual(detail.objectValue?["identifier"], .string(Self.groceriesID))
        XCTAssertEqual(detail.objectValue?["id"], .int(20))
        XCTAssertEqual(detail.objectValue?["folderId"], .int(2))
        XCTAssertEqual(detail.objectValue?["title"], .string("Groceries"))
        XCTAssertEqual(detail.objectValue?["wordCount"], .int(7))
        XCTAssertNotEqual(detail.objectValue?["revisionHint"]?.stringValue, nil)
        let outline = try XCTUnwrap(detail.objectValue?["outline"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(outline.first?["level"], .int(1))
        XCTAssertEqual(outline.first?["text"], .string("Groceries"))
        let checklist = try XCTUnwrap(detail.objectValue?["checklistItems"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(checklist.map { $0["text"]?.stringValue }, ["Milk", "Eggs"])
        XCTAssertEqual(checklist.map { $0["checked"]?.boolValue }, [true, false])
        XCTAssertEqual(detail.objectValue?["tags"]?.arrayValue, [.string("groceries")])
        let attachments = try XCTUnwrap(detail.objectValue?["attachments"]?.arrayValue)
        XCTAssertTrue(
            attachments.contains { $0.objectValue?["@id"] == .string(Self.imageID) },
            "attachments: \(attachments)"
        )
        XCTAssertTrue(
            try XCTUnwrap(detail.objectValue?["markdown"]?.stringValue).contains("- [x] Milk")
        )

        let byRowKey = try await call(
            "notes_query_workspace",
            ["operation": "detail", "identifier": .int(21)]
        )
        XCTAssertEqual(byRowKey.objectValue?["identifier"], .string(Self.pieID))

        do {
            _ = try await call(
                "notes_query_workspace",
                ["operation": "detail", "identifier": .string("99999999-9999-4999-8999-999999999999")]
            )
            XCTFail("an unknown note must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("No note matches"), "\(error)")
        }

        let mentions = try await call("notes_query_workspace", ["operation": "mentions", "query": "app"])
        let mentionItems = try XCTUnwrap(mentions.objectValue?["items"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(mentionItems.map { $0["name"]?.stringValue }, ["Apple pie"])
        XCTAssertEqual(mentionItems.first?["type"], .string("resource_link"))
        XCTAssertEqual(mentionItems.first?["uri"], .string("notesctl://note/\(Self.pieID)"))

        let wider = try await call("notes_query_workspace", ["operation": "mentions", "query": "a"])
        let widerNames = (wider.objectValue?["items"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["name"]?.stringValue
        }
        // Prefix matches come before contains matches among the notes.
        XCTAssertEqual(Array(widerNames.prefix(2)), ["Apple pie", "Trip plan"])
        XCTAssertTrue(widerNames.contains("Groceries tagged"), "\(widerNames)")
    }

    // MARK: Structured search combinations

    func testStructuredSearchBooleanCombinations() async throws {
        func search(_ query: String) async throws -> [String] {
            resultIDs(try await call("notes_fetch", ["structuredQuery": .string(query)]))
        }
        func check(_ query: String, _ expected: [String]) async throws {
            let ids = try await search(query)
            XCTAssertEqual(ids, expected, query)
        }
        try await check("folder:Notes AND has:checklist", [Self.tripID, Self.groceriesID])
        try await check("account:iCloud AND tag:travel", [Self.tripID])
        try await check("account:\"On My Mac\"", [])
        try await check("folder:Recipes", [])
        try await check("folder:Desserts", [Self.pieID])
        try await check("has:image", [Self.groceriesID])
        try await check("has:table", [Self.tripID])
        try await check("has:link", [Self.groceriesID])
        try await check("has:attachment", [Self.tripID, Self.groceriesID])
        try await check("has:drawing", [])
        try await check("words:>7", [Self.tripID])
        try await check("words:>=7", [Self.tripID, Self.pieID, Self.groceriesID])
        try await check("words:>1000", [])
        try await check("created:2026-01-02", [Self.pieID])
        try await check("created:>=2026-01-03", [Self.tripID])
        try await check("created:2026", [Self.tripID, Self.pieID, Self.groceriesID])
        try await check("modified:2026-01", [Self.tripID, Self.pieID, Self.groceriesID])
        try await check("modified:<2026-01-11", [Self.groceriesID])
        try await check("folder:Notes AND NOT tag:groceries", [Self.tripID])
        try await check("folder:Notes -tag:groceries", [Self.tripID])
        try await check("(tag:groceries OR tag:travel) AND folder:Notes", [Self.tripID, Self.groceriesID])
        try await check("title:pie", [Self.pieID])
        try await check("body:Lisbon", [Self.tripID])
        try await check("text:\"apple pie\"", [Self.pieID, Self.groceriesID])
        try await check("Lisbon", [Self.tripID])
        // checklist:done needs every item done; groceries has Eggs open.
        try await check("checklist:done", [])
        try await check("checklist:open", [Self.tripID, Self.groceriesID])
        try await check("pinned:false", [Self.tripID, Self.pieID])
        try await check("locked:true", [])

        // The folder argument still scopes a structured query.
        let scoped = try await call(
            "notes_fetch",
            ["structuredQuery": .string("tag:groceries"), "folder": .string("Desserts")]
        )
        XCTAssertEqual(resultIDs(scoped), [])

        do {
            _ = try await search("has:bogus")
            XCTFail("an unknown has: facet must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unknown facet"), "\(error)")
        }
    }

    // MARK: Scoped link lists

    func testListLinksScopedByFolderAccountAndIncludeInline() async throws {
        func links(_ arguments: [String: Value]) async throws -> [[String: Value]] {
            let result = try await call("notes_list_links", arguments)
            return try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.compactMap(\.objectValue))
        }
        let notesFolder = try await links(["folder": "Notes"])
        XCTAssertEqual(notesFolder.count, 1)
        XCTAssertEqual(notesFolder.first?["kind"], .string("note"))
        XCTAssertEqual(notesFolder.first?["noteIdentifier"], .string(Self.groceriesID))
        XCTAssertEqual(notesFolder.first?["folder"], .string("Notes"))
        XCTAssertEqual(notesFolder.first?["account"], .string("iCloud"))
        XCTAssertEqual(
            notesFolder.first?["accountIdentifier"],
            .string("11111111-1111-4111-8111-111111111111")
        )

        let withInline = try await links(["folder": "Notes", "includeInline": .bool(true)])
        XCTAssertEqual(Set(withInline.compactMap { $0["kind"]?.stringValue }), ["note", "inline"])
        XCTAssertTrue(withInline.contains { $0["url"] == .string("https://example.com/pie") })

        let dessertsLinks = try await links(["folder": "Desserts"])
        XCTAssertEqual(dessertsLinks.count, 0)
        // An account the store does not have refuses rather than listing none.
        do {
            _ = try await links(["account": "On My Mac"])
            XCTFail("an unknown account must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("no account is named"), "\(error)")
        }

        let byAccount = try await links(["account": "iCloud"])
        XCTAssertEqual(byAccount.map { $0["kind"]?.stringValue }, ["note"])
        let byAccountInline = try await links(["account": "iCloud", "include_inline": .bool(true)])
        XCTAssertEqual(Set(byAccountInline.compactMap { $0["kind"]?.stringValue }), ["note", "inline"])
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func resultIDs(_ result: Value) -> [String] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue
        }
    }
}

// MARK: - Locked folderless drafts, attachment bytes, and drawing rows

/// Stores the main fixture does not carry, kept separate so its counts and
/// pages stay as they are: a locked note with no folder (an abandoned
/// draft only the database rows name), a non-image file attachment, and a
/// drawing attachment that exists only as its fallback preview image.
final class NotesFixtureExtraTests: XCTestCase {
    static let openID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAE1"
    static let lockedInFolderID = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBE2"
    static let lockedFolderlessID = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCE3"
    static let unlockedFolderlessID = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDE4"
    static let fileNoteID = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEE5"
    static let fileAttachmentID = "ABABABAB-ABAB-4ABA-8ABA-ABABABABABAB"
    static let drawingAttachmentID = "CDCDCDCD-CDCD-4CDC-8CDC-CDCDCDCDCDCD"

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func makeStore() throws -> NotesFixtureStore {
        try NotesFixtureStore.makeStore(
            notes: [
                NotesFixtureNote(
                    primaryKey: 40,
                    identifier: Self.openID,
                    title: "Open note",
                    folderKey: 2,
                    creationDate: date("2026-02-01T09:00:00Z"),
                    modificationDate: date("2026-02-02T09:00:00Z"),
                    runs: [NotesFixtureRun(text: "Open note\nJust text")]
                ),
                NotesFixtureNote(
                    primaryKey: 41,
                    identifier: Self.lockedInFolderID,
                    title: "Locked in folder",
                    folderKey: 2,
                    creationDate: date("2026-02-01T09:00:00Z"),
                    modificationDate: date("2026-02-03T09:00:00Z"),
                    locked: true,
                    passwordHint: "in-folder hint",
                    runs: [NotesFixtureRun(text: "Locked in folder\nSecret body")]
                ),
                NotesFixtureNote(
                    primaryKey: 42,
                    identifier: Self.lockedFolderlessID,
                    title: "Abandoned draft",
                    snippet: "Draft snippet",
                    creationDate: date("2026-02-04T09:00:00Z"),
                    modificationDate: date("2026-02-05T09:00:00Z"),
                    locked: true,
                    passwordHint: "draft hint",
                    runs: [NotesFixtureRun(text: "Abandoned draft\nSecret draft")]
                ),
                NotesFixtureNote(
                    primaryKey: 43,
                    identifier: Self.unlockedFolderlessID,
                    title: "Folderless open",
                    creationDate: date("2026-02-06T09:00:00Z"),
                    modificationDate: date("2026-02-07T09:00:00Z"),
                    runs: [NotesFixtureRun(text: "Folderless open\nNo folder")]
                ),
                NotesFixtureNote(
                    primaryKey: 44,
                    identifier: Self.fileNoteID,
                    title: "With files",
                    folderKey: 2,
                    creationDate: date("2026-02-08T09:00:00Z"),
                    modificationDate: date("2026-02-09T09:00:00Z"),
                    runs: [
                        NotesFixtureRun(text: "With files\n", style: 0),
                        NotesFixtureRun(
                            text: "\u{FFFC}",
                            attachmentID: Self.fileAttachmentID,
                            attachmentType: "com.apple.pdf"
                        ),
                        NotesFixtureRun(text: "\n"),
                        NotesFixtureRun(
                            text: "\u{FFFC}",
                            attachmentID: Self.drawingAttachmentID,
                            attachmentType: "com.apple.drawing"
                        ),
                        NotesFixtureRun(text: "\nSketched ideas"),
                    ]
                ),
            ],
            folders: [
                NotesFixtureFolder(primaryKey: 2, identifier: "DefaultFolder-CloudKit", name: "Notes")
            ],
            attachments: [
                NotesFixtureAttachment(
                    primaryKey: 50,
                    identifier: Self.fileAttachmentID,
                    noteKey: 44,
                    typeUTI: "com.apple.pdf",
                    title: "report.pdf",
                    media: NotesFixtureMedia(
                        primaryKey: 51,
                        identifier: "EFEFEFEF-EFEF-4EFE-8EFE-EFEFEFEFEFEF",
                        fileName: "report.pdf",
                        generation: "GEN-1",
                        fileData: Data("PDF-BYTES-123".utf8)
                    )
                ),
                NotesFixtureAttachment(
                    primaryKey: 52,
                    identifier: Self.drawingAttachmentID,
                    noteKey: 44,
                    typeUTI: "com.apple.drawing",
                    title: "Sketch",
                    fallbackImageData: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
                ),
            ]
        )
    }

    func testLockedFetchListsFolderlessLockedDrafts() async throws {
        let fixture = try makeStore()
        let service = fixture.service()
        let fetched = try await service.call(tool: "notes_fetch", with: ["locked": .bool(true)])
        let result = try XCTUnwrap(fetched)
        let rows = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.compactMap(\.objectValue))
        let ids = rows.compactMap { $0["@id"]?.stringValue }
        XCTAssertTrue(ids.contains(Self.lockedInFolderID), "\(ids)")
        XCTAssertTrue(ids.contains(Self.lockedFolderlessID), "\(ids)")
        XCTAssertFalse(ids.contains(Self.unlockedFolderlessID), "\(ids)")
        XCTAssertFalse(ids.contains(Self.openID), "\(ids)")

        let draft = try XCTUnwrap(rows.first { $0["@id"] == .string(Self.lockedFolderlessID) })
        XCTAssertEqual(draft["name"], .string("Abandoned draft"))
        XCTAssertEqual(draft["isLocked"], .bool(true))
        XCTAssertEqual(draft["passwordHint"], .string("draft hint"))
        XCTAssertEqual(draft["abstract"], .string("Draft snippet"))
        XCTAssertNil(draft["isPartOf"], "a folderless draft has no folder to open: \(draft)")
        XCTAssertTrue(
            try XCTUnwrap(result.objectValue?["description"]?.stringValue)
                .contains("locked notes with no folder"),
            "\(result)"
        )
    }

    func testAttachmentBytesReturnsOriginalFileAndRefusesBySize() async throws {
        let fixture = try makeStore()
        let service = fixture.service()
        let fetched = try await service.call(
            tool: "notes_attachment_bytes",
            with: ["id": .string(Self.fileNoteID), "attachmentId": .string(Self.fileAttachmentID)]
        )
        let result = try XCTUnwrap(fetched)
        XCTAssertEqual(result.objectValue?["status"], .string("ok"))
        // TopoText reads a plain PDF file attachment as kind file; the UTI
        // still names the PDF type.
        XCTAssertEqual(result.objectValue?["kind"], .string("file"))
        XCTAssertEqual(result.objectValue?["uti"], .string("com.apple.pdf"))
        XCTAssertEqual(result.objectValue?["filename"], .string("report.pdf"))
        XCTAssertEqual(result.objectValue?["bytes"], .int(13))
        XCTAssertEqual(result.objectValue?["original"], .bool(true))
        XCTAssertEqual(result.objectValue?["sha256"]?.stringValue?.count, 64)
        let decoded = try XCTUnwrap(
            result.objectValue?["data"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        )
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "PDF-BYTES-123")

        do {
            _ = try await service.call(
                tool: "notes_attachment_bytes",
                with: [
                    "id": .string(Self.fileNoteID), "attachmentId": .string(Self.fileAttachmentID),
                    "maxBytes": .int(4),
                ]
            )
            XCTFail("a 13-byte file over a 4-byte limit must refuse")
        } catch {
            XCTAssertTrue(String(describing: error).contains("over the 4-byte limit"), "\(error)")
        }
    }

    /// The drawing row the builder can express, and the seam it cannot cross.
    ///
    /// The builder writes a real `ICAttachment` row (`ZTYPEUTI`
    /// `com.apple.drawing`) plus the body's attachment run, so TopoText
    /// reads the attachment as kind `drawing`: `has:drawing` matches and
    /// `notes_attachments` lists it. Strokes are a different seam.
    /// `notes_list_drawings` never reads this snapshot: it dispatches the
    /// `drawing.get` action to the live NotesShared bridge
    /// (`NotesPrivate.listDrawings` → `NotesSharedBridge.m`), which decodes
    /// PKDrawing/Paper payloads out of the running Notes store, and
    /// `NotesService` offers no bridge-injection point (only
    /// `notesDirectoryOverride`), so a fixture store cannot answer it
    /// without faking the service layer. The builder also has no
    /// PKDrawing payload to offer such a seam. The shaping half
    /// (`drawingsWithSVG`) is covered with a fake bridge in
    /// `NotesPrivateTests.testListDrawingsShapesEachDrawingAndTheJoinedSVG`;
    /// what is missing for an end-to-end fixture read is a bridge seam in
    /// `NotesService` plus a serialized-stroke payload in the builder.
    func testDrawingAttachmentSurfacesAsDrawingAndItsPreviewBytesRefuse() async throws {
        let fixture = try makeStore()
        let service = fixture.service()

        let fetchedOrNil = try await service.call(
            tool: "notes_fetch",
            with: ["structuredQuery": .string("has:drawing")]
        )
        let fetched = try XCTUnwrap(fetchedOrNil)
        let fetchedIDs = (fetched.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue
        }
        XCTAssertEqual(fetchedIDs, [Self.fileNoteID])

        let listedOrNil = try await service.call(
            tool: "notes_attachments",
            with: ["id": .string(Self.fileNoteID)]
        )
        let listed = try XCTUnwrap(listedOrNil)
        let attachments = try XCTUnwrap(listed.objectValue?["itemListElement"]?.arrayValue?.compactMap(\.objectValue))
        let drawing = attachments.first { $0["@id"] == .string(Self.drawingAttachmentID) }
        XCTAssertNotNil(drawing, "attachments: \(attachments)")
        XCTAssertEqual(drawing?["kind"], .string("drawing"))

        // The only file on disk for this drawing is its fallback preview
        // image, so the bytes tool refuses it instead of passing the
        // preview off as the original.
        do {
            _ = try await service.call(
                tool: "notes_attachment_bytes",
                with: ["id": .string(Self.fileNoteID), "attachmentId": .string(Self.drawingAttachmentID)]
            )
            XCTFail("a fallback preview must not be returned as the original")
        } catch {
            XCTAssertTrue(String(describing: error).contains("only a preview"), "\(error)")
        }
    }
}

// MARK: - Workspace mutate over fixture-backed reads

/// The journaled dispatcher over tools whose reads come from a fixture
/// store. The provider tools are the dispatch seam `NotesWorkspaceTests`
/// already fakes; here their `get` and preview reads are answered from the
/// real `NotesService` over a synthetic store, so the refusals the
/// dispatcher journals (a checklist match that is missing or ambiguous, a
/// section-link heading that is missing or ambiguous, an after-match
/// paragraph that is missing or ambiguous) are resolved against fixture
/// structure, not invented item lists. The link previews mirror the
/// bridge's own dry-run refusals in `NotesSharedBridge.m`
/// (`findSectionParagraph`, `resolveAfterMatchingParagraph`); the writes
/// themselves still need the live bridge and are not exercised here.
final class NotesFixtureMutateTests: XCTestCase {
    static let bakingID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAF1"
    static let folderID = "DefaultFolder-CloudKit"

    private var fixture: NotesFixtureStore!
    private var service: NotesService!

    override func setUpWithError() throws {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso)!
        }
        fixture = try NotesFixtureStore.makeStore(
            notes: [
                NotesFixtureNote(
                    primaryKey: 40,
                    identifier: Self.bakingID,
                    title: "Baking",
                    folderKey: 2,
                    creationDate: date("2026-03-01T09:00:00Z"),
                    modificationDate: date("2026-03-02T09:00:00Z"),
                    runs: [
                        NotesFixtureRun(text: "Baking\n", style: 0),
                        NotesFixtureRun(text: "Directions\n", style: 1),
                        NotesFixtureRun(text: "Mix the flour\n"),
                        NotesFixtureRun(text: "Directions\n", style: 1),
                        NotesFixtureRun(text: "Baking tips\n", style: 2),
                        NotesFixtureRun(text: "Apple pie\n", style: 103, checked: false),
                        NotesFixtureRun(text: "Apple tart\n", style: 103, checked: false),
                        NotesFixtureRun(text: "Buy milk\n", style: 103, checked: false),
                    ]
                )
            ],
            folders: [
                NotesFixtureFolder(primaryKey: 2, identifier: "DefaultFolder-CloudKit", name: "Notes")
            ]
        )
        service = fixture.service()
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    /// Records every call the dispatcher makes and answers reads from the
    /// fixture through the real service.
    private final class FixtureBackedTools: @unchecked Sendable {
        let service: NotesService
        var received: [String: [[String: Value]]] = [:]
        var checklistReads = 0
        var linkReads = 0

        init(service: NotesService) {
            self.service = service
        }

        func blocks(of noteID: String) async throws -> [[String: Value]] {
            let called = try await service.call(
                tool: "notes_read",
                with: ["id": .string(noteID), "format": .string("blocks")]
            )
            let result = try XCTUnwrap(called)
            return (result.objectValue?["blocks"]?.arrayValue ?? []).compactMap(\.objectValue)
        }

        func tool(named name: String) -> Tool {
            Tool(
                name: name,
                description: "fixture-backed fake",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(title: name, readOnlyHint: false, openWorldHint: false)
            ) { arguments in
                self.received[name, default: []].append(arguments)
                let noteID = arguments["id"]?.stringValue ?? ""
                if name == "notes_checklist", arguments["action"]?.stringValue == "get" {
                    self.checklistReads += 1
                    let checklistBlocks = try await self.blocks(of: noteID)
                    let items: [Value] =
                        checklistBlocks
                        .filter { $0["style"] == .string("checklist") }
                        .enumerated()
                        .map { index, block in
                            Value.object([
                                "index": .int(index),
                                "text": .string(block["text"]?.stringValue ?? ""),
                                "done": block["checked"] ?? .bool(false),
                            ])
                        }
                    return Value.object(["items": .array(items), "total": .int(items.count)])
                }
                if name == "notes_link" {
                    self.linkReads += 1
                    let blocks = try await self.blocks(of: noteID)
                    if let heading = arguments["heading"]?.stringValue {
                        try Self.resolveHeading(heading, in: blocks)
                    }
                    if let afterMatch = arguments["afterMatch"]?.stringValue {
                        try Self.resolveAfterMatch(afterMatch, in: blocks)
                    }
                }
                var result: [String: Value] = ["native": .string(name)]
                if arguments["dryRun"]?.boolValue == true {
                    result["revisionBefore"] = .string("fixture-revision")
                }
                return Value.object(result)
            }
        }

        func dispatcher(store: NotesWorkspaceJournalStore) -> NotesWorkspaceMutateDispatcher {
            let names = ["notes_checklist", "notes_link", "notes_pin"]
            return NotesWorkspaceMutateDispatcher(
                toolsProvider: { names.map { self.tool(named: $0) } },
                journal: store
            )
        }

        func calls(to name: String, action: String? = nil) -> Int {
            (received[name] ?? []).filter {
                action == nil || $0["action"]?.stringValue == action
            }.count
        }

        /// The bridge's section-heading resolution over fixture blocks:
        /// an exact case-insensitive heading wins, else the one heading
        /// containing the text; none or several refuse.
        private static func resolveHeading(_ heading: String, in blocks: [[String: Value]]) throws {
            let want = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let headings =
                blocks
                .filter { $0["style"] == .string("heading") || $0["style"] == .string("subheading") }
                .map { ($0["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let exact = headings.filter { $0.lowercased() == want }
            let containing = headings.filter {
                $0.lowercased() != want && $0.lowercased().contains(want)
            }
            let matches = exact.isEmpty ? containing : exact
            if matches.isEmpty {
                throw WorkspaceMutateError(
                    code: "invalid_request",
                    message: "heading '\(heading)' not found in target note"
                )
            }
            if matches.count > 1 {
                throw WorkspaceMutateError(
                    code: "ambiguous_paragraph",
                    message:
                        "heading '\(heading)' matches \(matches.count) headings; "
                        + "use the exact heading text or a paragraph ID"
                )
            }
        }

        /// The bridge's after-match resolution over fixture blocks:
        /// whole-paragraph trimmed equality, glyphs dropped.
        private static func resolveAfterMatch(_ match: String, in blocks: [[String: Value]]) throws {
            func normalized(_ text: String) -> String {
                text.replacingOccurrences(of: "\u{FFFC}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let wanted = normalized(match)
            let matches = blocks.filter {
                normalized($0["text"]?.stringValue ?? "") == wanted
            }.count
            if matches == 0 {
                throw WorkspaceMutateError(
                    code: "paragraph_not_found",
                    message: "No visible paragraph exactly matches afterMatch"
                )
            }
            if matches > 1 {
                throw WorkspaceMutateError(
                    code: "ambiguous_paragraph",
                    message: "More than one visible paragraph exactly matches afterMatch"
                )
            }
        }
    }

    private func journalFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-fixture-mutate-\(UUID().uuidString).json")
    }

    private func checkArguments(match: String) -> [String: Value] {
        [
            "note_uuid": .string(Self.bakingID),
            "folder_identifier": .string(Self.folderID),
            "kind": .string("check"),
            "change": .object(["match": .string(match)]),
        ]
    }

    func testPreviewCheckMatchRefusalsReplayAndConflictOverFixture() async throws {
        let tools = FixtureBackedTools(service: service)
        let dispatcher = tools.dispatcher(store: NotesWorkspaceJournalStore(file: journalFile()))

        // "apple" contains-matches two fixture checklist items and exactly
        // matches none, so the preview refuses as ambiguous — journaled.
        let ambiguous = try await dispatcher.run(
            operationID: "fixture-check-amb1",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "apple")
        )
        XCTAssertTrue(ambiguous.isError)
        XCTAssertEqual(ambiguous.value.objectValue?["code"]?.stringValue, "ambiguous_paragraph")
        XCTAssertEqual(
            ambiguous.value.objectValue?["message"]?.stringValue,
            "match fits 2 checklist items; use a longer match or the item index"
        )
        XCTAssertEqual(tools.checklistReads, 1)
        XCTAssertEqual(tools.calls(to: "notes_checklist", action: "set"), 0)

        // A replay returns the recorded refusal without reading again.
        let replay = try await dispatcher.run(
            operationID: "fixture-check-amb1",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "apple")
        )
        XCTAssertEqual(replay.value, ambiguous.value)
        XCTAssertEqual(tools.checklistReads, 1)

        // The same ID with a different match conflicts, again without a read.
        let conflict = try await dispatcher.run(
            operationID: "fixture-check-amb1",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "milk")
        )
        XCTAssertTrue(conflict.isError)
        XCTAssertEqual(conflict.value.objectValue?["code"]?.stringValue, "operation_conflict")
        XCTAssertEqual(tools.checklistReads, 1)
        XCTAssertEqual(tools.calls(to: "notes_checklist", action: "set"), 0)

        // A match no fixture item contains refuses as not found.
        let missing = try await dispatcher.run(
            operationID: "fixture-check-miss1",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "zzz")
        )
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.value.objectValue?["code"]?.stringValue, "invalid_request")
        XCTAssertEqual(missing.value.objectValue?["message"]?.stringValue, "Checklist item not found")
        XCTAssertEqual(tools.checklistReads, 2)
        XCTAssertEqual(tools.calls(to: "notes_checklist", action: "set"), 0)

        // An exact match resolves to its fixture index and previews.
        let found = try await dispatcher.run(
            operationID: "fixture-check-ok01",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "buy milk")
        )
        XCTAssertFalse(found.isError)
        XCTAssertEqual(found.value.objectValue?["revisionBefore"]?.stringValue, "fixture-revision")
        let set = tools.received["notes_checklist"]?.last
        XCTAssertEqual(set?["action"]?.stringValue, "set")
        XCTAssertEqual(set?["index"]?.intValue, 2)
        XCTAssertEqual(set?["dryRun"]?.boolValue, true)
        XCTAssertEqual(tools.checklistReads, 3)

        let foundReplay = try await dispatcher.run(
            operationID: "fixture-check-ok01",
            tool: "notes_preview_change",
            arguments: checkArguments(match: "buy milk")
        )
        XCTAssertEqual(foundReplay.value, found.value)
        XCTAssertEqual(tools.calls(to: "notes_checklist", action: "set"), 1)
        XCTAssertEqual(tools.checklistReads, 3)
    }

    func testPreviewSectionLinkHeadingRefusalsOverFixture() async throws {
        let tools = FixtureBackedTools(service: service)
        let dispatcher = tools.dispatcher(store: NotesWorkspaceJournalStore(file: journalFile()))
        func sectionArguments(heading: String) -> [String: Value] {
            [
                "note_uuid": .string(Self.bakingID),
                "folder_identifier": .string(Self.folderID),
                "kind": .string("section_link"),
                "change": .object(["heading": .string(heading)]),
            ]
        }

        let missing = try await dispatcher.run(
            operationID: "fixture-head-miss1",
            tool: "notes_preview_change",
            arguments: sectionArguments(heading: "Missing")
        )
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.value.objectValue?["code"]?.stringValue, "invalid_request")
        XCTAssertEqual(
            missing.value.objectValue?["message"]?.stringValue,
            "heading 'Missing' not found in target note"
        )
        // The refusal is journaled: a replay does not read the note again.
        let replay = try await dispatcher.run(
            operationID: "fixture-head-miss1",
            tool: "notes_preview_change",
            arguments: sectionArguments(heading: "Missing")
        )
        XCTAssertEqual(replay.value, missing.value)
        XCTAssertEqual(tools.linkReads, 1)

        let ambiguous = try await dispatcher.run(
            operationID: "fixture-head-amb1",
            tool: "notes_preview_change",
            arguments: sectionArguments(heading: "Directions")
        )
        XCTAssertTrue(ambiguous.isError)
        XCTAssertEqual(ambiguous.value.objectValue?["code"]?.stringValue, "ambiguous_paragraph")
        XCTAssertEqual(
            ambiguous.value.objectValue?["message"]?.stringValue,
            "heading 'Directions' matches 2 headings; use the exact heading text or a paragraph ID"
        )

        let found = try await dispatcher.run(
            operationID: "fixture-head-ok01",
            tool: "notes_preview_change",
            arguments: sectionArguments(heading: "Baking tips")
        )
        XCTAssertFalse(found.isError)
        XCTAssertEqual(found.value.objectValue?["revisionBefore"]?.stringValue, "fixture-revision")
        XCTAssertEqual(tools.received["notes_link"]?.last?["heading"]?.stringValue, "Baking tips")
    }

    func testPreviewLinkAfterMatchRefusalsOverFixture() async throws {
        let tools = FixtureBackedTools(service: service)
        let dispatcher = tools.dispatcher(store: NotesWorkspaceJournalStore(file: journalFile()))
        func linkArguments(afterMatch: String) -> [String: Value] {
            [
                "note_uuid": .string(Self.bakingID),
                "folder_identifier": .string(Self.folderID),
                "kind": .string("link"),
                "change": .object([
                    "mode": .string("url"),
                    "url": .string("https://example.com/baking"),
                    "after_match": .string(afterMatch),
                ]),
            ]
        }

        let missing = try await dispatcher.run(
            operationID: "fixture-after-miss1",
            tool: "notes_preview_change",
            arguments: linkArguments(afterMatch: "No such paragraph")
        )
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.value.objectValue?["code"]?.stringValue, "paragraph_not_found")
        XCTAssertEqual(
            missing.value.objectValue?["message"]?.stringValue,
            "No visible paragraph exactly matches afterMatch"
        )

        // Two fixture paragraphs read exactly "Directions".
        let ambiguous = try await dispatcher.run(
            operationID: "fixture-after-amb1",
            tool: "notes_preview_change",
            arguments: linkArguments(afterMatch: "Directions")
        )
        XCTAssertTrue(ambiguous.isError)
        XCTAssertEqual(ambiguous.value.objectValue?["code"]?.stringValue, "ambiguous_paragraph")

        let found = try await dispatcher.run(
            operationID: "fixture-after-ok1",
            tool: "notes_preview_change",
            arguments: linkArguments(afterMatch: "Mix the flour")
        )
        XCTAssertFalse(found.isError)
        XCTAssertEqual(found.value.objectValue?["revisionBefore"]?.stringValue, "fixture-revision")
        XCTAssertEqual(
            tools.received["notes_link"]?.last?["afterMatch"]?.stringValue,
            "Mix the flour"
        )
    }
}
