import Foundation
import OSLog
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
// is still running and the person can act before Notes quits. When the database can't be read, a note
// that Notes scripting says has attachments (or can't count) is left alone, and a check whose last
// read failed is reported as unverified, never as passed.
//
// On 2026-12-02 Notes' own delete marked a trashed note's attachments about 45 seconds later. So after
// a trash iMCP watches the rows in the background for about 90 seconds and clears any mark
// (`startTrashWatch`), and `notes_recover` clears marks again when the note is restored.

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
            sqlite3_open_v2(
                url.path,
                &connection,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_PRIVATECACHE,
                nil
            ) == SQLITE_OK
        else {
            sqlite3_close(connection)
            throw NotesAttachmentGuardError(message: "the Notes database can't be opened")
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 1000)

        let folderQuery = """
            SELECT f.ZFOLDERTYPE, f.ZPARENT FROM ZICCLOUDSYNCINGOBJECT n
            LEFT JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER
            WHERE n.Z_PK = ? AND n.Z_ENT = (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = 'ICNote')
            """
        var exists = false
        var folderType: Int64 = 0
        var parent: Int64?
        try run(connection, folderQuery, [notePrimaryKey]) { statement in
            exists = true
            folderType = sqlite3_column_type(statement, 0) == SQLITE_NULL ? 0 : sqlite3_column_int64(statement, 0)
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
        for (index, key) in keys.enumerated() {
            guard sqlite3_bind_int64(statement, Int32(index + 1), key) == SQLITE_OK else {
                throw NotesAttachmentGuardError(
                    message:
                        "the Notes database could not bind parameters (\(String(cString: sqlite3_errmsg(connection))))"
                )
            }
        }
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
    /// Set when the change was made but the rows could not be read back afterwards, so nothing vouches for them.
    var warning: String? = nil
    /// Set when a background watch of the note's rows was started after a trash (`startTrashWatch`).
    var watchSeconds: Int? = nil
}

/// What a background watch of a trashed note found (`NotesAttachmentGuard.watchTrashed`).
struct NotesTrashWatchReport: Sendable, Equatable {
    enum Ending: String, Sendable {
        /// Every read was made and no attachment was missing.
        case finished
        /// The note left Recently Deleted (restored or moved), so there was nothing left to watch.
        case leftRecentlyDeleted
        /// The note is gone, for example because Recently Deleted was emptied.
        case gone
        /// An attachment row disappeared, which no cleared mark can bring back.
        case attachmentMissing
    }

    var ending: Ending
    var reads = 0
    var failedReads = 0
    /// How many times marks were found and cleared.
    var marksCleared = 0
    /// Clears that failed (for example with Private Notes features off).
    var clearFailures = 0
    var missing: [String] = []
}

struct NotesAttachmentGuard: Sendable {
    typealias Unmark = @Sendable (_ scriptID: String) async throws -> Void

    let reader: any NotesAttachmentReading
    let backups: NotesAttachmentBackupStore
    /// How long to wait before each read after a change. Notes marks rows a moment later, not at once.
    let delays: [Duration]
    /// How long to wait before each read while watching a recovered note (`settle`).
    let watchDelays: [Duration]
    /// How long to wait before each read while watching a trashed note in the background (`watchTrashed`).
    let trashWatchDelays: [Duration]
    /// Clears Notes' marks on a note's attachments. Without it, no background watch starts after a trash.
    let unmark: Unmark?

    init(
        reader: any NotesAttachmentReading,
        backups: NotesAttachmentBackupStore = NotesAttachmentBackupStore(root: NotesAttachmentBackupStore.defaultRoot),
        delays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)],
        watchDelays: [Duration] = NotesAttachmentGuard.settleDelays,
        trashWatchDelays: [Duration] = NotesAttachmentGuard.trashWatchDelays,
        unmark: Unmark? = nil
    ) {
        self.reader = reader
        self.backups = backups
        self.delays = delays
        self.watchDelays = watchDelays
        self.trashWatchDelays = trashWatchDelays
        self.unmark = unmark
    }

    /// The guard the app uses: it reads the Notes database and clears marks after a trash through the bridge.
    static func live(reader: any NotesAttachmentReading) -> NotesAttachmentGuard {
        NotesAttachmentGuard(reader: reader, unmark: bridgeUnmark)
    }

    /// A guard for code that has no database to read, such as tests of other behavior. It still refuses a move
    /// out of a folder that scripting calls Recently Deleted, because it can't tell whether the note has attachments.
    static let unreadable = NotesAttachmentGuard(
        reader: UnreadableAttachments(),
        backups: NotesAttachmentBackupStore(root: FileManager.default.temporaryDirectory),
        delays: [],
        watchDelays: [],
        trashWatchDelays: []
    )

    /// Clears marks through the NotesShared bridge's `attachments.unmark`, which needs Private Notes features.
    static let bridgeUnmark: Unmark = { scriptID in
        guard NotesPrivate.isEnabled(defaults: .standard) else {
            throw NotesAttachmentGuardError(message: "Private Notes features are off, so marks can't be cleared")
        }
        _ = try await NotesPrivate.perform(NotesPrivate.Request(action: "attachments.unmark", args: ["id": scriptID]))
    }

    static let restoreAdvice =
        "Restore it in the Notes app instead: open Recently Deleted and use Recover (the Edit menu's Recover, or the Recover button)."

    static let accessAdvice =
        "iMCP+ reads the Notes database to check a note's attachments, which needs Full Disk Access for iMCP+ (System Settings, Privacy & Security, Full Disk Access)."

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
                    "\"\(title)\" is in Recently Deleted and iMCP+ could not check whether it has attachments (\(error.localizedDescription)), so it was not moved. \(Self.restoreAdvice)"
            )
        }
        let inTrash = state.inRecentlyDeleted || folderName.map(NotesFolderNames.isRecentlyDeleted) == true
        guard inTrash else { return nil }
        let count = max(state.contentRows.count, scriptAttachmentCount)
        return count > 0 ? count : nil
    }

    /// Saves the note's attachment rows before a change. Returns nil only when the note is known to have no
    /// attachments: the database shows none, or the database can't be read and Notes scripting counts none.
    ///
    /// Throws, so that nothing is changed, when the note has attachments and the backup can't be written, and
    /// when the database can't be read while scripting counts attachments or couldn't count them
    /// (`scriptAttachmentCount` is nil). A backup needs the rows, which only the database has.
    func snapshot(
        scriptID: String,
        title: String,
        action: String,
        scriptAttachmentCount: Int?
    ) async throws -> NotesAttachmentSnapshot? {
        let state: NotesAttachmentState
        do {
            state = try await reader.state(ofNote: scriptID)
        } catch {
            if scriptAttachmentCount == 0 { return nil }
            let what =
                scriptAttachmentCount.map { "has \($0) attachment\($0 == 1 ? "" : "s")" }
                ?? "may have attachments (Notes could not count them)"
            throw NotesAttachmentGuardError(
                message:
                    "\"\(title)\" \(what), and iMCP+ could not read the Notes database to back them up first (\(error.localizedDescription)), so nothing was changed. \(Self.accessAdvice)"
            )
        }
        guard !state.rows.isEmpty else { return nil }
        do {
            let file = try backups.save(note: scriptID, title: title, action: action, rows: state.rows)
            return NotesAttachmentSnapshot(scriptID: scriptID, rows: state.rows, backup: file)
        } catch {
            throw NotesAttachmentGuardError(
                message:
                    "\"\(title)\" has attachments and iMCP+ could not save a backup of them first (\(error.localizedDescription)), so nothing was changed."
            )
        }
    }

    /// Reads the rows again, a few times over a few seconds, and throws when one is gone or marked for deletion.
    ///
    /// - Parameter scriptID: the note's id after the change, when the change gave it a new one.
    /// - Returns: a warning when the last read failed: the change is done, but its attachments are unchecked.
    func verify(
        _ snapshot: NotesAttachmentSnapshot,
        scriptID: String? = nil,
        title: String,
        action: String
    ) async throws -> String? {
        var lastError: Error? = NotesAttachmentGuardError(message: "no read was made")
        for delay in delays {
            if delay > .zero { try await Task.sleep(for: delay) }
            let after: NotesAttachmentState
            do {
                after = try await reader.state(ofNote: scriptID ?? snapshot.scriptID)
                lastError = nil
            } catch {
                lastError = error
                continue
            }
            let problems = Self.problems(before: snapshot.rows, after: after)
            if !problems.isEmpty {
                throw NotesAttachmentGuardError(
                    message:
                        "\(action) \"\(title)\" was carried out, but Notes lost or marked for deletion \(problems.count) of its \(snapshot.rows.count) attachments (\(problems.joined(separator: "; "))). Notes removes marked attachments when it quits, so don't quit Notes yet. The attachments' details are saved in \(snapshot.backup.path)."
                )
            }
        }
        return lastError.map { Self.unverified(snapshot, title: title, action: action, error: $0) }
    }

    /// The warning for a change that was made but whose attachments could not be read back.
    static func unverified(_ snapshot: NotesAttachmentSnapshot, title: String, action: String, error: Error) -> String {
        "\(action) \"\(title)\" was carried out, but iMCP+ could not read the Notes database afterwards to check its \(snapshot.rows.count) attachments (\(error.localizedDescription)), so they are unverified. Check the note in Notes before quitting Notes. The attachments' details are saved in \(snapshot.backup.path)."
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

    /// What `settle` found.
    struct Settled: Sendable, Equatable {
        /// How many times a mark had to be cleared again.
        var repairs: Int
        /// Set when the last read failed: the recover is done, but its attachments are unchecked.
        var warning: String?
    }

    /// Watches the note's attachment rows after a recover. A row marked for deletion is cleared again with `repair`;
    /// a row that is gone can't be, so it ends the watch.
    ///
    /// - Throws: when a row is missing, or one is still marked after the last read that worked.
    func settle(
        _ snapshot: NotesAttachmentSnapshot,
        scriptID: String? = nil,
        title: String,
        action: String,
        repair: @Sendable () async throws -> Void
    ) async throws -> Settled {
        // After a recover no row may be marked, including one that was marked before it.
        let baseline = Self.unmarked(snapshot.rows)
        let id = scriptID ?? snapshot.scriptID
        var repairs = 0
        var last: [String] = []
        var missing = false
        var lastError: Error? = NotesAttachmentGuardError(message: "no read was made")
        var repairedSinceRead = false
        for delay in watchDelays {
            if delay > .zero { try await Task.sleep(for: delay) }
            let after: NotesAttachmentState
            do {
                after = try await reader.state(ofNote: id)
                lastError = nil
            } catch {
                lastError = error
                continue
            }
            repairedSinceRead = false
            let found = Self.assess(before: baseline, after: after)
            last = found.missing + found.marked
            if !found.missing.isEmpty {
                missing = true
                break
            }
            if !found.marked.isEmpty {
                repairs += 1
                repairedSinceRead = true
                try? await repair()
            }
        }
        // The last repair has not been read back yet.
        if repairedSinceRead {
            try Task.checkCancellation()
            do {
                last = Self.problems(before: baseline, after: try await reader.state(ofNote: id))
                lastError = nil
            } catch {
                // Cancellation is not an unverified read: propagate it rather
                // than reporting a warning to a caller who has gone away.
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        // A final read that failed vouches for nothing, but a row already seen missing is a loss either way.
        if let lastError, !missing {
            return Settled(
                repairs: repairs,
                warning: Self.unverified(snapshot, title: title, action: action, error: lastError)
            )
        }
        guard last.isEmpty else {
            throw NotesAttachmentGuardError(
                message:
                    "\(action) \"\(title)\" was carried out, but Notes lost or marked for deletion \(last.count) of its \(snapshot.rows.count) attachments (\(last.joined(separator: "; "))). Notes removes marked attachments when it quits, so don't quit Notes yet. The attachments' details are saved in \(snapshot.backup.path)."
            )
        }
        return Settled(repairs: repairs, warning: nil)
    }

    /// Reads the rows a few times (`delays`) after a change to a note's tables or attachments (`notes_edit`'s object
    /// edits). `removing` holds the identifiers of attachments the change deleted on purpose, which may be marked or
    /// gone; every other row must still be there and not newly marked. A new mark is cleared with `repair` when there is
    /// one, and read again.
    ///
    /// - Throws: when a kept row is missing, or still marked after the last read that worked.
    /// - Returns: how many times a mark was cleared, and a warning when the last read failed.
    func confirm(
        _ snapshot: NotesAttachmentSnapshot,
        removing: Set<String>,
        title: String,
        action: String,
        repair: (@Sendable () async throws -> Void)?
    ) async throws -> Settled {
        let kept = snapshot.rows.filter { !removing.contains($0.id) }
        var repairs = 0
        var last: [String] = []
        var lastError: Error? = NotesAttachmentGuardError(message: "no read was made")
        var repairedSinceRead = false
        for delay in delays {
            if delay > .zero { try await Task.sleep(for: delay) }
            let after: NotesAttachmentState
            do {
                after = try await reader.state(ofNote: snapshot.scriptID)
                lastError = nil
            } catch {
                lastError = error
                continue
            }
            repairedSinceRead = false
            let found = Self.assess(before: kept, after: after)
            last = found.missing + found.marked
            if !found.missing.isEmpty { break }
            if !found.marked.isEmpty, let repair {
                repairs += 1
                repairedSinceRead = true
                try? await repair()
            }
        }
        if repairedSinceRead {
            try Task.checkCancellation()
            do {
                last = Self.problems(before: kept, after: try await reader.state(ofNote: snapshot.scriptID))
                lastError = nil
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        if !last.isEmpty {
            throw NotesAttachmentGuardError(
                message:
                    "\(action) on \"\(title)\" was carried out, but Notes lost or marked for deletion \(last.count) of the \(kept.count) attachments it kept (\(last.joined(separator: "; "))). Notes removes marked attachments when it quits, so don't quit Notes yet. The attachments' details are saved in \(snapshot.backup.path)."
            )
        }
        if let lastError {
            return Settled(
                repairs: repairs,
                warning: Self.unverified(snapshot, title: title, action: action, error: lastError)
            )
        }
        return Settled(repairs: repairs, warning: nil)
    }

    private static func unmarked(_ rows: [NotesAttachmentRow]) -> [NotesAttachmentRow] {
        rows.map { row in
            var copy = row
            copy.markedForDeletion = false
            return copy
        }
    }

    // MARK: Watching a trashed note

    /// How long `watchTrashed` waits before each read: about 90 seconds in all, since Notes' own delete has
    /// marked a trashed note's attachments about 45 seconds after the delete.
    static let trashWatchDelays: [Duration] = Array(repeating: .seconds(5), count: 18)

    /// About how many seconds this guard's trash watch lasts.
    var trashWatchSeconds: Int {
        Int(trashWatchDelays.reduce(Duration.zero, +).components.seconds)
    }

    /// Watches a note that was just moved to Recently Deleted and clears any mark Notes puts on its attachments,
    /// so that the note keeps them until Recently Deleted is emptied. Stops early when the note leaves Recently
    /// Deleted, is gone, or loses a row.
    func watchTrashed(_ snapshot: NotesAttachmentSnapshot) async -> NotesTrashWatchReport {
        var report = NotesTrashWatchReport(ending: .finished)
        let baseline = Self.unmarked(snapshot.rows)
        for delay in trashWatchDelays {
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return report }
            }
            guard let after = try? await reader.state(ofNote: snapshot.scriptID) else {
                report.failedReads += 1
                continue
            }
            report.reads += 1
            guard after.exists else {
                report.ending = .gone
                return report
            }
            guard after.inRecentlyDeleted else {
                report.ending = .leftRecentlyDeleted
                return report
            }
            let found = Self.assess(before: baseline, after: after)
            if !found.missing.isEmpty {
                report.ending = .attachmentMissing
                report.missing = found.missing
                return report
            }
            if !found.marked.isEmpty, let unmark {
                do {
                    try await unmark(snapshot.scriptID)
                    report.marksCleared += 1
                } catch {
                    report.clearFailures += 1
                }
            }
        }
        return report
    }

    /// Starts `watchTrashed` in the background and returns at once. The snapshot comes back with `watchSeconds`
    /// set, or unchanged when this guard can't clear marks (no `unmark`) or has no reads to make.
    func startTrashWatch(_ snapshot: NotesAttachmentSnapshot, title: String) -> NotesAttachmentSnapshot {
        guard unmark != nil, !trashWatchDelays.isEmpty else { return snapshot }
        let watcher = self
        Task.detached(priority: .utility) {
            let report = await watcher.watchTrashed(snapshot)
            trashWatchLog.info(
                "Trash watch of \"\(title, privacy: .private)\" (\(snapshot.scriptID, privacy: .private)) ended \(report.ending.rawValue, privacy: .public) after \(report.reads, privacy: .public) reads (\(report.failedReads, privacy: .public) failed); marks cleared \(report.marksCleared, privacy: .public) times, \(report.clearFailures, privacy: .public) clears failed; missing: \(report.missing.joined(separator: "; "), privacy: .private)"
            )
        }
        var watched = snapshot
        watched.watchSeconds = trashWatchSeconds
        return watched
    }

    /// What a trash reply says about a running watch.
    static func watchNotice(seconds: Int) -> String {
        "iMCP+ is watching the note's attachments in the background for about \(seconds) seconds and clears any mark Notes puts on them, because Notes' delete has marked a trashed note's attachments about 45 seconds later. If the note is restored after that, notes_recover clears Notes' marks."
    }
}

private let trashWatchLog = Logger.service("notes-attachments")

private struct UnreadableAttachments: NotesAttachmentReading {
    func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
        throw NotesAttachmentGuardError(message: "no database")
    }
}
