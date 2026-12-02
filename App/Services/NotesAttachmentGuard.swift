import Foundation
import SQLite3

// Notes can lose a note's attachments when the note leaves Recently Deleted.
//
// Reproduced on 2026-12-01 on throwaway notes: moving a note out of Recently Deleted with the
// scripting `move` command makes Notes set `ZMARKEDFORDELETION = 1` on every attachment row of the
// note (link cards and images alike), even when Notes itself put the note in Recently Deleted.
// Notes then deletes those rows for good the next time it quits. So a note with attachments does not
// leave Recently Deleted through scripting. `NotesRecover` takes it out with Notes' own recover code
// instead (NotesShared, in this process), clears any mark on its attachments, and watches the rows
// for a while (`NotesAttachmentGuard.settle`).
//
// Every other trash or move of a note that has attachments is checked: the attachment rows are
// saved to a backup folder first and read again afterwards, so that a loss is reported while Notes
// is still running and the person can act before Notes quits.

/// One attachment of a note, as the Notes database holds it.
struct NotesAttachmentRow: Codable, Equatable, Sendable {
    var id: String
    var type: String?
    var name: String?
    var url: String?
    var summary: String?
    var mediaFiles: [String]
    var markedForDeletion: Bool

    var label: String { name ?? url ?? type ?? id }
    var signature: [String] { [type ?? "", name ?? "", url ?? ""] + mediaFiles }

    /// A tag, mention, note link, or calculation result: an object in the text that has no file.
    var isInline: Bool { type?.hasPrefix("com.apple.notes.inlinetextattachment") == true }
}

/// What the database says about one note: whether it exists, where it sits, and its attachment rows.
struct NotesAttachmentState: Equatable, Sendable {
    var exists: Bool
    /// Whether the note is in Recently Deleted, or in a folder that is.
    var inRecentlyDeleted: Bool
    var rows: [NotesAttachmentRow]

    /// The attachments that carry content, which is what a restore can lose.
    var contentRows: [NotesAttachmentRow] { rows.filter { !$0.isInline } }
}

protocol NotesAttachmentReading: Sendable {
    /// The state of the note with this scripting id. Throws when the database can't be read.
    func state(ofNote scriptID: String) async throws -> NotesAttachmentState
}

/// Why an attachment check stopped a change, or found a loss.
struct NotesAttachmentGuardError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

// MARK: - The database

/// Reads attachment rows from the Notes database, opened read-only.
struct NotesDatabaseAttachmentReader: NotesAttachmentReading {
    typealias FolderAccess =
        @Sendable (_ read: @Sendable (URL) throws -> NotesAttachmentState) async throws -> NotesAttachmentState

    let access: FolderAccess

    func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
        guard let parsed = NotesScriptID(scriptID), parsed.kind == .note else {
            throw NotesAttachmentGuardError(message: "\(scriptID) is not a Notes note id")
        }
        return try await access { folder in
            try NotesAttachmentTable.state(
                databaseAt: folder.appendingPathComponent("NoteStore.sqlite"),
                notePrimaryKey: parsed.primaryKey
            )
        }
    }
}

enum NotesAttachmentTable {
    static func state(databaseAt url: URL, notePrimaryKey: Int64) throws -> NotesAttachmentState {
        var connection: OpaquePointer?
        guard FileManager.default.fileExists(atPath: url.path),
            sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else {
            sqlite3_close(connection)
            throw NotesAttachmentGuardError(message: "the Notes database can't be opened")
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 1000)

        let folderQuery = """
            SELECT f.ZFOLDERTYPE, f.ZPARENT FROM ZICCLOUDSYNCINGOBJECT n
            JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER
            WHERE n.Z_PK = ? AND n.Z_ENT = (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = 'ICNote')
            """
        var exists = false
        var folderType: Int64 = 0
        var parent: Int64?
        try run(connection, folderQuery, [notePrimaryKey]) { statement in
            exists = true
            folderType = sqlite3_column_int64(statement, 0)
            parent = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 1)
        }
        var trashed = exists && folderType == 1
        var depth = 0
        while exists, !trashed, let next = parent, depth < 12 {
            depth += 1
            var nextParent: Int64?
            var nextType: Int64 = 0
            try run(connection, "SELECT ZFOLDERTYPE, ZPARENT FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK = ?", [next]) {
                statement in
                nextType = sqlite3_column_int64(statement, 0)
                nextParent = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 1)
            }
            trashed = nextType == 1
            parent = nextParent
        }

        let rowQuery = """
            SELECT a.ZIDENTIFIER, a.ZTYPEUTI, a.ZTITLE, a.ZURLSTRING, a.ZSUMMARY, a.ZFILENAME, m.ZFILENAME,
                   a.ZMARKEDFORDELETION
            FROM ZICCLOUDSYNCINGOBJECT a
            LEFT JOIN ZICCLOUDSYNCINGOBJECT m ON m.Z_PK = a.ZMEDIA
            WHERE a.ZNOTE = ? AND a.Z_ENT = (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = 'ICAttachment')
            ORDER BY a.Z_PK
            """
        var rows: [NotesAttachmentRow] = []
        try run(connection, rowQuery, [notePrimaryKey]) { statement in
            let files = [5, 6].compactMap { text(statement, Int32($0)) }.filter { !$0.isEmpty }
            rows.append(
                NotesAttachmentRow(
                    id: text(statement, 0) ?? "",
                    type: text(statement, 1),
                    name: text(statement, 2),
                    url: text(statement, 3),
                    summary: text(statement, 4),
                    mediaFiles: files,
                    markedForDeletion: sqlite3_column_int64(statement, 7) != 0
                )
            )
        }
        return NotesAttachmentState(exists: exists, inRecentlyDeleted: trashed, rows: rows)
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func run(
        _ connection: OpaquePointer?,
        _ sql: String,
        _ keys: [Int64],
        row: (OpaquePointer?) -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw NotesAttachmentGuardError(
                message: "the Notes database could not be read (\(String(cString: sqlite3_errmsg(connection))))"
            )
        }
        defer { sqlite3_finalize(statement) }
        for (index, key) in keys.enumerated() { sqlite3_bind_int64(statement, Int32(index + 1), key) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default:
                throw NotesAttachmentGuardError(
                    message: "the Notes database could not be read (\(String(cString: sqlite3_errmsg(connection))))"
                )
            }
        }
    }
}

// MARK: - Backups

/// Saves the attachment rows of a note before a change, so a loss can be put right by hand.
struct NotesAttachmentBackupStore: Sendable {
    let root: URL

    static let defaultRoot: URL =
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("iMCP", isDirectory: true)
        .appendingPathComponent("NotesAttachmentBackups", isDirectory: true)

    private struct Backup: Codable {
        var note: String
        var title: String
        var action: String
        var saved: String
        var attachments: [NotesAttachmentRow]
    }

    /// Writes one file for the note into a new folder named for the time. Returns the file.
    func save(note scriptID: String, title: String, action: String, rows: [NotesAttachmentRow], now: Date = Date())
        throws -> URL
    {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let folder = root.appendingPathComponent("\(stamp.string(from: now))-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = scriptID.split(separator: "/").last.map(String.init) ?? "note"
        let file = folder.appendingPathComponent("\(key).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let saved = ISO8601DateFormatter().string(from: now)
        try encoder.encode(Backup(note: scriptID, title: title, action: action, saved: saved, attachments: rows))
            .write(to: file, options: .atomic)
        return file
    }
}

// MARK: - The guard

/// A note's attachment rows as they were before a change.
struct NotesAttachmentSnapshot: Sendable, Equatable {
    var scriptID: String
    var rows: [NotesAttachmentRow]
    var backup: URL
}

struct NotesAttachmentGuard: Sendable {
    let reader: any NotesAttachmentReading
    let backups: NotesAttachmentBackupStore
    /// How long to wait before each read after a change. Notes marks rows a moment later, not at once.
    let delays: [Duration]
    /// How long to wait before each read while watching a recovered note (`settle`).
    let watchDelays: [Duration]

    init(
        reader: any NotesAttachmentReading,
        backups: NotesAttachmentBackupStore = NotesAttachmentBackupStore(root: NotesAttachmentBackupStore.defaultRoot),
        delays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)],
        watchDelays: [Duration] = NotesAttachmentGuard.settleDelays
    ) {
        self.reader = reader
        self.backups = backups
        self.delays = delays
        self.watchDelays = watchDelays
    }

    /// A guard for code that has no database to read, such as tests of other behavior. It still refuses a move
    /// out of a folder that scripting calls Recently Deleted, because it can't tell whether the note has attachments.
    static let unreadable = NotesAttachmentGuard(
        reader: UnreadableAttachments(),
        backups: NotesAttachmentBackupStore(root: FileManager.default.temporaryDirectory),
        delays: [],
        watchDelays: []
    )

    static let restoreAdvice =
        "Restore it in the Notes app instead: open Recently Deleted and use Recover (the Edit menu's Recover, or the Recover button)."

    /// How many attachments a note has that a move out of Recently Deleted could lose, or nil when the note is
    /// not in Recently Deleted or has none. Such a move goes through `NotesRecover`, not scripting.
    ///
    /// Throws when the note is in Recently Deleted and iMCP can't tell whether it has attachments.
    ///
    /// - Parameter folderName: the note's folder as scripting reports it, used when the database can't be read.
    func attachmentsLeavingRecentlyDeleted(
        scriptID: String,
        title: String,
        folderName: String?,
        scriptAttachmentCount: Int
    ) async throws -> Int? {
        let state: NotesAttachmentState
        do {
            state = try await reader.state(ofNote: scriptID)
        } catch {
            guard let folderName, NotesFolderNames.isRecentlyDeleted(folderName) else { return nil }
            throw NotesAttachmentGuardError(
                message:
                    "\"\(title)\" is in Recently Deleted and iMCP could not check whether it has attachments (\(error.localizedDescription)), so it was not moved. \(Self.restoreAdvice)"
            )
        }
        let inTrash = state.inRecentlyDeleted || folderName.map(NotesFolderNames.isRecentlyDeleted) == true
        guard inTrash else { return nil }
        let count = max(state.contentRows.count, scriptAttachmentCount)
        return count > 0 ? count : nil
    }

    /// Saves the note's attachment rows. Returns nil when the note has none, or when the database can't be read.
    ///
    /// Throws when there are rows and the backup can't be written, so the change doesn't go ahead without one.
    func snapshot(scriptID: String, title: String, action: String) async throws -> NotesAttachmentSnapshot? {
        guard let state = try? await reader.state(ofNote: scriptID), !state.rows.isEmpty else { return nil }
        do {
            let file = try backups.save(note: scriptID, title: title, action: action, rows: state.rows)
            return NotesAttachmentSnapshot(scriptID: scriptID, rows: state.rows, backup: file)
        } catch {
            throw NotesAttachmentGuardError(
                message:
                    "\"\(title)\" has attachments and iMCP could not save a backup of them first (\(error.localizedDescription)), so nothing was changed."
            )
        }
    }

    /// Reads the rows again, a few times over a few seconds, and throws when one is gone or marked for deletion.
    ///
    /// - Parameter scriptID: the note's id after the change, when the change gave it a new one.
    func verify(
        _ snapshot: NotesAttachmentSnapshot,
        scriptID: String? = nil,
        title: String,
        action: String
    ) async throws {
        for delay in delays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let after = try? await reader.state(ofNote: scriptID ?? snapshot.scriptID) else { continue }
            let problems = Self.problems(before: snapshot.rows, after: after)
            if !problems.isEmpty {
                throw NotesAttachmentGuardError(
                    message:
                        "\(action) \"\(title)\" was carried out, but Notes lost or marked for deletion \(problems.count) of its \(snapshot.rows.count) attachments (\(problems.joined(separator: "; "))). Notes removes marked attachments when it quits, so don't quit Notes yet. The attachments' details are saved in \(snapshot.backup.path)."
                )
            }
        }
    }

    /// The attachments that are gone or marked for deletion, each described.
    static func problems(before: [NotesAttachmentRow], after: NotesAttachmentState) -> [String] {
        let found = assess(before: before, after: after)
        return found.missing + found.marked
    }

    /// The attachments that are gone, and the ones newly marked for deletion, each described.
    static func assess(before: [NotesAttachmentRow], after: NotesAttachmentState) -> (
        missing: [String], marked: [String]
    ) {
        var remaining = after.rows
        var unmatched: [NotesAttachmentRow] = []
        var found: [(NotesAttachmentRow, NotesAttachmentRow)] = []
        for row in before {
            if let index = remaining.firstIndex(where: { $0.id == row.id }) {
                found.append((row, remaining.remove(at: index)))
            } else {
                unmatched.append(row)
            }
        }
        // A move to another account makes new rows, so what is left is matched by what it holds.
        var missing: [String] = []
        for row in unmatched {
            if let index = remaining.firstIndex(where: { $0.signature == row.signature }) {
                found.append((row, remaining.remove(at: index)))
            } else {
                missing.append("\(row.label) is missing")
            }
        }
        var marked: [String] = []
        for (old, current) in found where current.markedForDeletion && !old.markedForDeletion {
            marked.append("\(old.label) is marked for deletion")
        }
        return (missing, marked)
    }

    /// How long `settle` waits before each read: about half a minute in all, since Notes has marked rows
    /// as late as 25 seconds after a change.
    static let settleDelays: [Duration] = [
        .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(12),
    ]

    /// Watches the note's attachment rows after a recover. A row marked for deletion is cleared again with `repair`;
    /// a row that is gone can't be, so it ends the watch.
    ///
    /// - Returns: how many times a mark had to be cleared again.
    /// - Throws: when a row is missing, or one is still marked after the last read.
    func settle(
        _ snapshot: NotesAttachmentSnapshot,
        scriptID: String? = nil,
        title: String,
        action: String,
        repair: @Sendable () async throws -> Void
    ) async throws -> Int {
        // After a recover no row may be marked, including one that was marked before it.
        let baseline = snapshot.rows.map { row -> NotesAttachmentRow in
            var copy = row
            copy.markedForDeletion = false
            return copy
        }
        var repairs = 0
        var last: [String] = []
        var repairedSinceRead = false
        for delay in watchDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let after = try? await reader.state(ofNote: scriptID ?? snapshot.scriptID) else { continue }
            repairedSinceRead = false
            let found = Self.assess(before: baseline, after: after)
            last = found.missing + found.marked
            if !found.missing.isEmpty { break }
            if !found.marked.isEmpty {
                repairs += 1
                repairedSinceRead = true
                try? await repair()
            }
        }
        // The last repair has not been read back yet.
        if repairedSinceRead {
            if let after = try? await reader.state(ofNote: scriptID ?? snapshot.scriptID) {
                last = Self.problems(before: baseline, after: after)
            } else {
                last = []
            }
        }
        guard last.isEmpty else {
            throw NotesAttachmentGuardError(
                message:
                    "\(action) \"\(title)\" was carried out, but Notes lost or marked for deletion \(last.count) of its \(snapshot.rows.count) attachments (\(last.joined(separator: "; "))). Notes removes marked attachments when it quits, so don't quit Notes yet. The attachments' details are saved in \(snapshot.backup.path)."
            )
        }
        return repairs
    }
}

private struct UnreadableAttachments: NotesAttachmentReading {
    func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
        throw NotesAttachmentGuardError(message: "no database")
    }
}
