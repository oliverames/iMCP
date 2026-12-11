import Foundation
import SQLite3
import SystemConfiguration

// Safari's own files: its bookmarks and Reading List, its History, and iCloud Tabs.
//
// Safari has no scripting or framework interface for any of these,
// so iMCP reads the files that Safari keeps them in.
// macOS lets iMCP read them only while iMCP has Full Disk Access,
// and the sandbox only through the read-only exceptions in iMCP's entitlements.
// Nothing here writes to Safari's files.
// A database is copied, with its write-ahead log, into a temporary folder and read there,
// so Safari never waits for iMCP and never sees a reader of its own files.
// The parsers take a file or data, so tests can cover them without Safari.

/// Where Safari keeps the files that iMCP reads.
enum SafariLibraryFiles {
    static var safariFolder: URL {
        FileManager.userHomeDirectoryURL.appending(path: "Library/Safari", directoryHint: .isDirectory)
    }

    static var containerSafariFolder: URL {
        FileManager.userHomeDirectoryURL.appending(
            path: "Library/Containers/com.apple.Safari/Data/Library/Safari",
            directoryHint: .isDirectory
        )
    }

    static var bookmarks: URL { safariFolder.appending(path: "Bookmarks.plist") }
    static var history: URL { safariFolder.appending(path: "History.db") }
    static var cloudTabs: URL { containerSafariFolder.appending(path: "CloudTabs.db") }

    /// The largest bookmarks file that is read. Tens of thousands of bookmarks are far smaller.
    static let maximumBookmarksBytes = 100_000_000

    /// Reads a file, turning a refusal from macOS into an error that says what to grant.
    static func data(of url: URL) throws -> Data {
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maximumBookmarksBytes else {
                throw SafariError.libraryUnreadable(url.lastPathComponent, "it is too large")
            }
            return try Data(contentsOf: url)
        } catch let error as SafariError {
            throw error
        } catch {
            throw libraryError(url, error)
        }
    }

    /// The modification date of a file and its write-ahead log, whichever is later.
    static func modificationDate(of url: URL) -> Date? {
        let wal = URL(fileURLWithPath: url.path + "-wal")
        return [url, wal]
            .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .max()
    }

    static func libraryError(_ url: URL, _ error: any Error) -> SafariError {
        let nsError = error as NSError
        let missing =
            (nsError.domain == NSCocoaErrorDomain
                && (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError))
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
        if missing { return .libraryMissing(url.lastPathComponent) }
        return .libraryUnreadable(url.lastPathComponent, nsError.localizedDescription)
    }
}

// MARK: - Bookmarks and the Reading List

/// A page in Safari's Reading List.
struct SafariReadingListEntry: Equatable, Sendable {
    let title: String
    let url: String
    let addedDate: Date?
    /// When the person last opened it in the Reading List. An item never opened is unread.
    let lastViewedDate: Date?
    let previewText: String?

    var isUnread: Bool { lastViewedDate == nil }
}

/// Safari's bookmarks and Reading List, read from `Bookmarks.plist`.
struct SafariBookmarksLibrary: Equatable, Sendable {
    let bookmarks: SafariBookmarksSnapshot
    let readingList: [SafariReadingListEntry]
}

enum SafariBookmarksPlist {
    /// The names that Safari shows for its built-in folders.
    static let folderNames = [
        "BookmarksBar": "Favorites",
        "BookmarksMenu": "Bookmarks Menu",
    ]
    static let readingListTitle = "com.apple.ReadingList"

    /// Reads the property list that Safari keeps its bookmarks in.
    ///
    /// Folders are `WebBookmarkTypeList` and bookmarks are `WebBookmarkTypeLeaf`.
    /// The Reading List is the top-level folder titled `com.apple.ReadingList`,
    /// and its items are returned apart from the bookmarks.
    /// Proxies, such as the History entry, aren't bookmarks and are skipped.
    static func parse(_ data: Data) throws -> SafariBookmarksLibrary {
        let root: Any
        do {
            root = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw SafariError.libraryUnreadable("Bookmarks.plist", "it isn't a property list")
        }
        guard let dictionary = root as? [String: Any] else {
            throw SafariError.libraryUnreadable("Bookmarks.plist", "it has no bookmarks")
        }

        var bookmarks: [SafariBookmark] = []
        var folderPaths: [String] = []
        var readingList: [SafariReadingListEntry] = []

        func walk(_ children: [[String: Any]], folders: [String]) {
            for child in children {
                switch child["WebBookmarkType"] as? String {
                case "WebBookmarkTypeLeaf":
                    guard let url = (child["URLString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                        !url.isEmpty
                    else { continue }
                    let title = (child["URIDictionary"] as? [String: Any])?["title"] as? String ?? ""
                    bookmarks.append(
                        SafariBookmark(
                            title: title.isEmpty ? url : title,
                            url: url,
                            folders: folders,
                            addedDate: child["DateAdded"] as? Date
                        )
                    )
                case "WebBookmarkTypeList":
                    let rawTitle = child["Title"] as? String ?? ""
                    let children = child["Children"] as? [[String: Any]] ?? []
                    if folders.isEmpty, rawTitle == readingListTitle {
                        readingList += children.compactMap(readingListEntry)
                        continue
                    }
                    let title = folders.isEmpty ? (folderNames[rawTitle] ?? rawTitle) : rawTitle
                    let path = folders + [title.isEmpty ? "Untitled" : title]
                    folderPaths.append(path.joined(separator: "/"))
                    walk(children, folders: path)
                default:
                    continue
                }
            }
        }
        walk(dictionary["Children"] as? [[String: Any]] ?? [], folders: [])

        var seen = Set<String>()
        return SafariBookmarksLibrary(
            bookmarks: SafariBookmarksSnapshot(
                bookmarks: bookmarks,
                folderPaths: folderPaths.filter { seen.insert($0).inserted }
            ),
            readingList: readingList
        )
    }

    private static func readingListEntry(_ child: [String: Any]) -> SafariReadingListEntry? {
        guard child["WebBookmarkType"] as? String == "WebBookmarkTypeLeaf",
            let url = (child["URLString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !url.isEmpty
        else { return nil }
        let title = (child["URIDictionary"] as? [String: Any])?["title"] as? String ?? ""
        let details = child["ReadingList"] as? [String: Any] ?? [:]
        let preview = (details["PreviewText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SafariReadingListEntry(
            title: title.isEmpty ? url : title,
            url: url,
            addedDate: details["DateAdded"] as? Date,
            lastViewedDate: details["DateLastViewed"] as? Date,
            previewText: preview?.isEmpty == false ? preview : nil
        )
    }
}

// MARK: - SQLite

/// A value of a column, as SQLite stores it.
enum SafariSQLValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    var string: String? {
        if case .text(let text) = self { return text }
        return nil
    }

    var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .real(let value): value
        default: nil
        }
    }

    var int: Int? {
        switch self {
        case .integer(let value): Int(value)
        case .real(let value): Int(value)
        default: nil
        }
    }

    var bool: Bool { (int ?? 0) != 0 }

    var data: Data? {
        if case .blob(let data) = self { return data }
        return nil
    }
}

/// A connection to a private copy of one of Safari's databases.
final class SafariDatabase {
    private var connection: OpaquePointer?

    /// Opens a copy. The copy is iMCP's own, so it is opened for writing,
    /// which lets SQLite apply the write-ahead log that was copied beside it.
    init(copyAt url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let connection
        else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite could not open it"
            sqlite3_close(connection)
            throw SafariError.libraryUnreadable(url.lastPathComponent, message)
        }
        self.connection = connection
    }

    func close() {
        if let connection {
            sqlite3_close(connection)
            self.connection = nil
        }
    }

    deinit { close() }

    /// The names of a table's columns, or none when the table doesn't exist.
    func columns(of table: String) throws -> Set<String> {
        Set(try query("SELECT name FROM pragma_table_info(?)", [.text(table)]).compactMap { $0.first?.string })
    }

    func query(_ sql: String, _ bindings: [SafariSQLValue] = []) throws -> [[SafariSQLValue]] {
        guard let connection else {
            throw SafariError.libraryUnreadable("database", "database connection is closed")
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SafariError.libraryUnreadable("database", String(cString: sqlite3_errmsg(connection)))
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .real(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, transient)
            case .blob(let value):
                _ = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
                }
            }
        }

        var rows: [[SafariSQLValue]] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            let count = sqlite3_column_count(statement)
            rows.append((0 ..< count).map { Self.value(statement, $0) })
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw SafariError.libraryUnreadable("database", String(cString: sqlite3_errmsg(connection)))
        }
        return rows
    }

    private static func value(_ statement: OpaquePointer?, _ index: Int32) -> SafariSQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT: return .text(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }

    /// Copies a database and its write-ahead log into a temporary folder, opens the copy,
    /// and removes the folder when `read` returns.
    ///
    /// Safari's own files are only read, never opened as databases,
    /// so a query never holds a lock on them.
    /// The shared-memory index isn't copied; SQLite builds it again for the copy.
    static func withCopy<T>(of url: URL, _ read: (SafariDatabase) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "imcp-safari-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw SafariError.libraryUnreadable(url.lastPathComponent, error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: folder) }

        let copy = folder.appending(path: url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            throw SafariLibraryFiles.libraryError(url, error)
        }
        let wal = URL(fileURLWithPath: url.path + "-wal")
        if FileManager.default.fileExists(atPath: wal.path) {
            try? FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: copy.path + "-wal"))
        }
        let database = try SafariDatabase(copyAt: copy)
        defer { database.close() }
        return try read(database)
    }
}

// MARK: - iCloud Tabs

/// A device signed in to the same iCloud account, with the tabs it has open in Safari.
struct SafariCloudDevice: Equatable, Sendable {
    let id: String
    let name: String
    /// Apple's model identifier, such as `com.apple.iphone-duo-2` or `com.apple.macbookpro-14-2023-silver`.
    let typeIdentifier: String?
    let lastModified: Date?
    let tabs: [SafariCloudTab]

    /// Whether this is the entry that this Mac publishes, which `CloudTabs.db` lists beside the others.
    ///
    /// The database doesn't mark its own device, so it is found by the Mac's computer name,
    /// among the devices that are Macs and whose name no other device shares.
    func isThisMac(computerName: String?) -> Bool {
        guard let computerName, !computerName.isEmpty, typeIdentifier?.hasPrefix("com.apple.mac") == true else {
            return false
        }
        return name.caseInsensitiveCompare(computerName) == .orderedSame
    }

    /// This Mac's computer name, as Sharing settings shows it.
    static var computerName: String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }
}

struct SafariCloudTab: Equatable, Sendable {
    let id: String
    let title: String
    let url: String
    let isPinned: Bool
    let isShowingReader: Bool
}

enum SafariCloudTabs {
    /// Reads the devices and their tabs from Safari's `CloudTabs.db`.
    ///
    /// Devices are ordered by name, and each device's tabs in the order that the device shows them,
    /// when the database says; otherwise in the order they were stored.
    /// Columns that an older or newer Safari doesn't have are left out rather than refused.
    static func read(_ database: SafariDatabase) throws -> [SafariCloudDevice] {
        let deviceColumns = try database.columns(of: "cloud_tab_devices")
        let tabColumns = try database.columns(of: "cloud_tabs")
        guard deviceColumns.contains("device_uuid"), tabColumns.isSuperset(of: ["device_uuid", "url"]) else {
            throw SafariError.libraryUnreadable("CloudTabs.db", "it doesn't have the tables that iMCP+ knows")
        }

        func column(_ name: String, in columns: Set<String>) -> String {
            columns.contains(name) ? name : "NULL"
        }

        var tabsByDevice: [String: [(position: Double?, order: Int, tab: SafariCloudTab)]] = [:]
        let tabRows = try database.query(
            """
            SELECT \(column("tab_uuid", in: tabColumns)), device_uuid, \(column("title", in: tabColumns)), url,
                   \(column("is_pinned", in: tabColumns)), \(column("is_showing_reader", in: tabColumns)),
                   \(column("position", in: tabColumns))
            FROM cloud_tabs ORDER BY rowid
            """
        )
        for (order, row) in tabRows.enumerated() {
            guard let device = row[1].string, let url = row[3].string, !url.isEmpty else { continue }
            let title = row[2].string ?? ""
            let tab = SafariCloudTab(
                id: row[0].string ?? "\(device)-\(order)",
                title: title.isEmpty ? url : title,
                url: url,
                isPinned: row[4].bool,
                isShowingReader: row[5].bool
            )
            tabsByDevice[device, default: []].append((position(of: row[6]), order, tab))
        }

        let deviceRows = try database.query(
            """
            SELECT device_uuid, \(column("device_name", in: deviceColumns)),
                   \(column("last_modified", in: deviceColumns)),
                   \(column("device_type_identifier", in: deviceColumns))
            FROM cloud_tab_devices
            """
        )
        let devices = deviceRows.compactMap { row -> SafariCloudDevice? in
            guard let id = row[0].string else { return nil }
            let tabs = (tabsByDevice[id] ?? []).sorted { lhs, rhs in
                switch (lhs.position, rhs.position) {
                case let (left?, right?) where left != right: left < right
                case (_?, nil): true
                case (nil, _?): false
                default: lhs.order < rhs.order
                }
            }
            return SafariCloudDevice(
                id: id,
                name: row[1].string ?? "Unnamed device",
                typeIdentifier: row[3].string,
                lastModified: row[2].double.map(Date.init(timeIntervalSinceReferenceDate:)),
                tabs: tabs.map(\.tab)
            )
        }
        return devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The sort value that Safari stores for a tab: zlib-compressed JSON such as
    /// `{"sortValues":[{"changeID":0,"sortValue":37360,"deviceIdentifier":"…"}]}`.
    /// Uncompressed JSON and plain numbers are read too.
    static func position(of value: SafariSQLValue) -> Double? {
        if let number = value.double { return number }
        guard let stored = value.data ?? value.string.map({ Data($0.utf8) }) else { return nil }
        let data = inflate(stored) ?? stored
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let values = object["sortValues"] as? [[String: Any]],
            let first = values.first?["sortValue"] as? NSNumber
        else { return nil }
        return first.doubleValue
    }

    /// Inflates zlib data: a two-byte header, a DEFLATE stream, and a four-byte checksum.
    /// Foundation's `.zlib` reads the bare DEFLATE stream, so the header and checksum are dropped.
    static func inflate(_ data: Data) -> Data? {
        guard data.count > 6, data[data.startIndex] & 0x0F == 8,
            (UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1])) % 31 == 0
        else { return nil }
        let deflate = data.dropFirst(2).dropLast(4)
        return try? (Data(deflate) as NSData).decompressed(using: .zlib) as Data
    }
}

// MARK: - History

/// A page in Safari's History, with its latest visit.
struct SafariHistoryItem: Equatable, Sendable {
    let title: String
    let url: String
    let lastVisited: Date
    let visitCount: Int
}

/// A search of Safari's History.
struct SafariHistoryQuery: Equatable, Sendable {
    static let defaultLimit = 50
    static let maximumLimit = 200

    var text: String?
    var after: Date?
    var before: Date?
    var limit = defaultLimit
    var offset = 0

    func validated() throws -> SafariHistoryQuery {
        guard (1 ... Self.maximumLimit).contains(limit) else {
            throw SafariError.invalid("limit must be from 1 to \(Self.maximumLimit)")
        }
        guard offset >= 0 else { throw SafariError.invalid("offset can't be negative") }
        if let after, let before, after >= before {
            throw SafariError.invalid("after must be earlier than before")
        }
        return self
    }

    /// The pages that match, most recently visited first, and the number that matched before paging.
    ///
    /// A page matches when it was visited in the range and every word appears in its address or title.
    /// The title is the one from the page's latest visit that had one.
    func run(on database: SafariDatabase) throws -> (page: [SafariHistoryItem], total: Int) {
        var conditions: [String] = []
        var bindings: [SafariSQLValue] = []
        if let after {
            conditions.append("v.visit_time >= ?")
            bindings.append(.real(after.timeIntervalSinceReferenceDate))
        }
        if let before {
            conditions.append("v.visit_time < ?")
            bindings.append(.real(before.timeIntervalSinceReferenceDate))
        }
        let words = (text ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var having: [String] = []
        for word in words {
            having.append("(instr(lower(i.url), ?) > 0 OR instr(lower(coalesce(title, '')), ?) > 0)")
            bindings += [.text(word), .text(word)]
        }

        let matches = """
            SELECT i.url AS url,
                   (SELECT t.title FROM history_visits t
                    WHERE t.history_item = i.id AND coalesce(t.title, '') != ''
                    ORDER BY t.visit_time DESC LIMIT 1) AS title,
                   MAX(v.visit_time) AS last_visit,
                   i.visit_count AS visit_count
            FROM history_items i JOIN history_visits v ON v.history_item = i.id
            \(conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND "))
            GROUP BY i.id
            \(having.isEmpty ? "" : "HAVING " + having.joined(separator: " AND "))
            """
        let total = try database.query("SELECT COUNT(*) FROM (\(matches))", bindings).first?.first?.int ?? 0
        let rows = try database.query(
            "\(matches) ORDER BY last_visit DESC LIMIT ? OFFSET ?",
            bindings + [.integer(Int64(limit)), .integer(Int64(offset))]
        )
        let page = rows.compactMap { row -> SafariHistoryItem? in
            guard let url = row[0].string, let visited = row[2].double else { return nil }
            let title = row[1].string ?? ""
            return SafariHistoryItem(
                title: title.isEmpty ? url : title,
                url: url,
                lastVisited: Date(timeIntervalSinceReferenceDate: visited),
                visitCount: row[3].int ?? 0
            )
        }
        return (page, total)
    }
}
