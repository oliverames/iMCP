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
    var snippet: String? = nil
    var folderKey: Int64? = nil
    var creationDate: Date? = nil
    var modificationDate: Date? = nil
    var pinned: Bool = false
    var locked: Bool = false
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
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZSNIPPET, ZFOLDER,
                ZCREATIONDATE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZISPINNED, ZISPASSWORDPROTECTED,
                ZMARKEDFORDELETION, ZISSYSTEMPAPER)
            VALUES (?, 12, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .int(note.primaryKey), .text(note.identifier), .textOrNull(note.title),
                .textOrNull(note.snippet), .intOrNull(note.folderKey),
                .doubleOrNull(note.creationDate), .doubleOrNull(note.creationDate),
                .doubleOrNull(note.modificationDate), .int(note.pinned ? 1 : 0),
                .int(note.locked ? 1 : 0), .int(note.markedForDeletion ? 1 : 0),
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
            ZTITLE1 VARCHAR, ZSNIPPET VARCHAR, ZWIDGETSNIPPET VARCHAR, ZFOLDER INTEGER, ZCREATIONDATE1 TIMESTAMP,
            ZCREATIONDATE2 TIMESTAMP, ZCREATIONDATE3 TIMESTAMP, ZMODIFICATIONDATE1 TIMESTAMP, ZISPINNED INTEGER,
            ZISPASSWORDPROTECTED INTEGER, ZISSYSTEMPAPER INTEGER,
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
