import AppKit
import Foundation
import MCP
import OSLog

private let log = Logger.service("notes-upload")

/// Gets changes that iMCP wrote straight into the Notes database uploaded while Notes keeps running.
///
/// Notes decides what to upload from the upload state it holds in memory. A change written by another
/// process updates the database, not that memory, so Notes looks at the note, sees nothing new, and skips
/// it ("already pushed the latest version") until Notes is relaunched. A change that Notes saves itself does
/// upload, and it uploads the note as it is then, with the other process's edits. So after a burst of
/// database writes settles, this asks Notes, through its own scripting, to move each note that iMCP wrote and
/// that still waits to upload into the folder it is already in. Only notes that iMCP changed are moved, never one in
/// Recently Deleted (a scripting `move` marks such a note's attachments for deletion), and a write that can't name
/// its notes moves nothing. Nothing about the note changes, Notes comes to the front for none
/// of it, and the note uploads a few seconds later (Notes spaces its uploads out, so allow up to a minute).
///
/// It does nothing while Notes isn't running (the next launch uploads everything), asks about each note a few
/// times at most, and never quits or relaunches Notes.
actor NotesUploadNudge {
    static let shared = NotesUploadNudge()

    static let notesBundleID = "com.apple.Notes"
    /// Quiet time after the last write before the first round: one round per burst.
    static let defaultQuietPeriod: Duration = .seconds(8)
    /// How long to wait for Notes' own upload before checking again. Notes spaces its uploads out.
    static let defaultRecheckPeriod: Duration = .seconds(45)
    /// How many times a note is asked about, while it keeps waiting.
    static let maxAttemptsPerNote = 3
    /// The most notes in one script call.
    static let batchSize = 50

    /// What a round needs from outside, which tests replace.
    struct Environment: Sendable {
        var isNotesRunning: @Sendable () async -> Bool
        /// Of the notes named (ids or UUIDs), the ids of those that wait to upload, or nil when they can't be read.
        var pendingNoteIDs: @Sendable (_ among: [String]) async -> [String]?
        /// The ids of every note that waits to upload, or nil when they can't be read. The explicit sync nudge
        /// (`syncNudge`) asks for these; the automatic rounds only ever ask about notes iMCP wrote.
        var allPendingNoteIDs: @Sendable () async -> [String]? = { nil }
        /// Moves each note into its own folder; returns the ids that Notes accepted.
        var touch: @Sendable ([String]) async -> [String]
        var sleep: @Sendable (Duration) async throws -> Void

        static let live = Environment(
            isNotesRunning: {
                !NSRunningApplication.runningApplications(withBundleIdentifier: NotesUploadNudge.notesBundleID).isEmpty
            },
            pendingNoteIDs: { among in
                guard NotesPrivate.isEnabled(defaults: .standard),
                    let result = try? await NotesPrivate.perform(.init(action: "sync.pending", args: ["ids": among]))
                else { return nil }
                return result["ids"] as? [String]
            },
            allPendingNoteIDs: {
                guard NotesPrivate.isEnabled(defaults: .standard),
                    let result = try? await NotesPrivate.perform(.init(action: "sync.pending", args: ["all": true]))
                else { return nil }
                return result["ids"] as? [String]
            },
            touch: { ids in
                (try? await AppleNotesScriptRunner().run(
                    NotesUploadNudge.script,
                    calling: NSAppleScript.Subroutine("touchNotes", [.strings(ids)])
                )) ?? []
            },
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    /// `move` to the folder a note is already in is a save made by Notes itself. Notes that don't answer to
    /// their id, or refuse (a locked note), are skipped.
    static let script = """
        on touchNotes(noteIDs)
        	set touched to {}
        	tell application "Notes"
        		repeat with anID in noteIDs
        			try
        				set theNote to note id (contents of anID)
        				move theNote to (container of theNote)
        				set end of touched to (contents of anID)
        			end try
        		end repeat
        	end tell
        	return touched
        end touchNotes
        """

    /// The notes to ask about now: none unless Notes is running, and not the ones asked about enough times.
    static func plan(notesRunning: Bool, pending: [String], attempts: [String: Int]) -> [String] {
        guard notesRunning else { return [] }
        return pending.filter { attempts[$0, default: 0] < maxAttemptsPerNote }
    }

    /// Whether this process nudges at all. Tests and a build without the setting on leave it off.
    nonisolated static let isEnabledByDefault =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil

    private let environment: Environment
    private let quietPeriod: Duration
    private let recheckPeriod: Duration
    private let enabled: Bool
    private var attempts: [String: Int] = [:]
    /// The notes iMCP wrote since the last round that found nothing to do, as the writes named them.
    private var written: [String] = []
    /// The most written notes remembered at once; the oldest go first.
    static let writtenLimit = 200
    private var round: Task<Void, Never>?
    private(set) var roundsRun = 0

    init(
        environment: Environment = .live,
        quietPeriod: Duration = NotesUploadNudge.defaultQuietPeriod,
        recheckPeriod: Duration = NotesUploadNudge.defaultRecheckPeriod,
        enabled: Bool = NotesUploadNudge.isEnabledByDefault
    ) {
        self.environment = environment
        self.quietPeriod = quietPeriod
        self.recheckPeriod = recheckPeriod
        self.enabled = enabled
    }

    /// Call after any write that goes into Notes' database from outside Notes, with the ids (store URIs or UUIDs)
    /// of the notes it changed. Each call restarts the quiet period, so a burst of writes gets one round. A write
    /// that names no note schedules nothing.
    nonisolated func noteWritten(ids: [String]) {
        let ids = ids.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        Task { await self.schedule(ids: ids) }
    }

    func schedule(ids: [String]) {
        guard enabled, !ids.isEmpty else { return }
        for id in ids where !written.contains(id) { written.append(id) }
        if written.count > Self.writtenLimit { written.removeFirst(written.count - Self.writtenLimit) }
        round?.cancel()
        round = Task { [environment, quietPeriod] in
            do { try await environment.sleep(quietPeriod) } catch { return }
            await self.runRounds()
        }
    }

    /// Waits for the round that is scheduled or running. For tests.
    func settle() async {
        await round?.value
    }

    private func runRounds() async {
        while !Task.isCancelled {
            let snapshot = written
            guard !snapshot.isEmpty, await environment.isNotesRunning(),
                let pending = await environment.pendingNoteIDs(snapshot),
                !Task.isCancelled
            else { return }
            // A note that no longer waits starts again with a clean count.
            attempts = attempts.filter { pending.contains($0.key) }
            let ids = Self.plan(notesRunning: true, pending: pending, attempts: attempts)
            guard !ids.isEmpty else {
                let checked = Set(snapshot)
                written.removeAll { checked.contains($0) }
                return
            }
            roundsRun += 1
            for start in stride(from: 0, to: ids.count, by: Self.batchSize) {
                let batch = Array(ids[start ..< min(start + Self.batchSize, ids.count)])
                for id in batch { attempts[id, default: 0] += 1 }
                let accepted = await environment.touch(batch)
                log.info(
                    "Asked Notes to save \(accepted.count, privacy: .public) of \(batch.count, privacy: .public) notes that wait to upload"
                )
            }
            do { try await environment.sleep(recheckPeriod) } catch { return }
        }
    }
}

// MARK: - Which notes a write changed

extension NotesUploadNudge {
    /// The keys under which a NotesShared tool names the notes it changes, in its arguments and result.
    static let privateNoteKeys: Set<String> = ["id", "ids"]
    /// The keys under which an engine tool names notes, at any depth of its arguments and result. They can also
    /// name folders or attachments; `sync.pending` matches only notes, so those are ignored there.
    static let engineNoteKeys: Set<String> = ["note_uuid", "note_id", "identifier", "identifiers"]

    /// The strings under `keys`, at any depth, in plain values (`[String: Any]`, arrays, strings) or MCP values.
    static func noteIDs(in value: Any?, keys: Set<String>) -> [String] {
        var found: [String] = []
        func walk(_ value: Any, named: Bool) {
            switch value {
            case let text as String where named: found.append(text)
            case let list as [Any]: list.forEach { walk($0, named: named) }
            case let object as [String: Any]: object.forEach { walk($0.value, named: keys.contains($0.key)) }
            case let tool as Value: if let unwrapped = Self.plain(tool) { walk(unwrapped, named: named) }
            default: break
            }
        }
        if let value { walk(value, named: false) }
        var seen = Set<String>()
        return found.map(normalized).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The UUID of a note named by a Notes link (`notes://showNote?identifier=<UUID>`), which the bridge
    /// can't match; store URIs and UUIDs are passed on as they are.
    static func normalized(_ id: String) -> String {
        guard id.lowercased().hasPrefix("notes:"), let components = URLComponents(string: id),
            let identifier = components.queryItems?.first(where: { $0.name.lowercased() == "identifier" })?.value,
            !identifier.isEmpty
        else { return id }
        return identifier
    }

    private static func plain(_ value: Value) -> Any? {
        switch value {
        case .string(let text): return text
        case .array(let list): return list.compactMap(plain)
        case .object(let object): return object.compactMapValues(plain)
        default: return nil
        }
    }
}

// MARK: - The explicit sync nudge

extension NotesUploadNudge {
    /// What an explicit sync nudge asks for. `ids` scopes it to those notes; without them it asks about every
    /// note that waits to upload. `wait` is the pause after touching before the first recheck (the Notes
    /// engine's sync-nudge `--wait`), and `timeout` bounds the whole wait for the uploads to finish.
    struct SyncNudgeOptions: Equatable, Sendable {
        var ids: [String]?
        var timeout: Duration = .seconds(120)
        var wait: Duration = .seconds(3)
        var pollInterval: Duration = .seconds(5)
    }

    /// How an explicit nudge ended. `uploaded` and `noPending` both mean nothing waits any more.
    struct SyncNudgeOutcome: Equatable, Sendable {
        var status: String
        /// The notes Notes accepted a touch for, in the order they were first accepted.
        var touchedIDs: [String]
        /// The notes still waiting when the wait ended; empty unless `timedOut`.
        var pendingIDs: [String]
        var touchRounds: Int

        static let uploaded = "uploaded"
        static let noPending = "no_pending"
        static let timedOut = "timed_out"

        var verified: Bool { status == Self.uploaded || status == Self.noPending }
    }

    /// Touches the pending notes now — the same move-into-own-folder the automatic rounds use, because a save
    /// made by Notes itself is what schedules its upload — and waits until none of them waits any more, or
    /// `timeout` passes. Each note is touched at most `maxAttemptsPerNote` times, then only waited on.
    ///
    /// This replaces the Notes engine's sync-nudge, which created and trashed a throwaway note through
    /// Notes.app to wake sync. That note uploads only itself, so it could never clear anyone else's pending
    /// upload; touching the pending notes themselves can, and leaves nothing behind to clean up.
    static func syncNudge(
        _ options: SyncNudgeOptions,
        environment: Environment
    ) async throws -> SyncNudgeOutcome {
        guard await environment.isNotesRunning() else {
            throw NotesPrivate.Failure(
                code: "notes_not_running",
                message:
                    "Notes is not running, so there is nothing to nudge. Open Notes first; its next launch uploads everything pending.",
            )
        }
        func pending() async throws -> [String] {
            let found: [String]?
            if let ids = options.ids {
                found = await environment.pendingNoteIDs(ids)
            } else {
                found = await environment.allPendingNoteIDs()
            }
            guard let found else {
                throw NotesPrivate.Failure(
                    code: "sync_pending_unavailable",
                    message:
                        "The notes waiting to upload could not be read, so nothing was touched. Check that Private Notes features are on, then try again.",
                )
            }
            return found
        }

        var pendingIDs = try await pending()
        guard !pendingIDs.isEmpty else {
            return SyncNudgeOutcome(status: SyncNudgeOutcome.noPending, touchedIDs: [], pendingIDs: [], touchRounds: 0)
        }

        var attempts: [String: Int] = [:]
        var touched: [String] = []
        var rounds = 0
        func touchRound(_ ids: [String]) async {
            let askable = ids.filter { attempts[$0, default: 0] < maxAttemptsPerNote }
            guard !askable.isEmpty else { return }
            rounds += 1
            for start in stride(from: 0, to: askable.count, by: batchSize) {
                let batch = Array(askable[start ..< min(start + batchSize, askable.count)])
                for id in batch { attempts[id, default: 0] += 1 }
                for id in await environment.touch(batch) where !touched.contains(id) {
                    touched.append(id)
                }
            }
        }

        await touchRound(pendingIDs)

        var elapsed: Duration = .zero
        if options.wait > .zero {
            let pause = min(options.wait, options.timeout)
            try await environment.sleep(pause)
            elapsed += pause
            pendingIDs = try await pending()
            if pendingIDs.isEmpty {
                return SyncNudgeOutcome(
                    status: SyncNudgeOutcome.uploaded,
                    touchedIDs: touched,
                    pendingIDs: [],
                    touchRounds: rounds
                )
            }
            if elapsed < options.timeout {
                await touchRound(pendingIDs)
            }
        }
        let poll = options.pollInterval > .zero ? options.pollInterval : .seconds(1)
        while elapsed < options.timeout {
            let step = min(poll, options.timeout - elapsed)
            try await environment.sleep(step)
            elapsed += step
            pendingIDs = try await pending()
            if pendingIDs.isEmpty {
                return SyncNudgeOutcome(
                    status: SyncNudgeOutcome.uploaded,
                    touchedIDs: touched,
                    pendingIDs: [],
                    touchRounds: rounds
                )
            }
            await touchRound(pendingIDs)
        }
        return SyncNudgeOutcome(
            status: SyncNudgeOutcome.timedOut,
            touchedIDs: touched,
            pendingIDs: pendingIDs,
            touchRounds: rounds
        )
    }
}

// MARK: - The sync push (quit and relaunch Notes)

/// Quits Notes gracefully and relaunches it hidden, so its launch-time sync sweep picks up changes written
/// outside Notes. This is the Notes engine's sync-push, including `--verify-folder`: each named folder is
/// first resolved in the Notes database, which proves it is saved whether or not the running Notes app has
/// adopted it yet, and after the relaunch and the sync-status readback it is looked for by exact name
/// through Notes scripting in its account, and under its parent folder when it has one. The database read
/// alone can never prove adoption, because it already holds folders the running app has not picked up;
/// scripting is the readout of what the running app itself lists. Upload stays unverified either way.
enum NotesSyncPush {
    /// One ordinary folder as the Notes database holds it, before Notes is asked to quit.
    struct FolderRecord: Equatable, Sendable {
        var identifier: String
        var name: String
        var account: String
        var parent: String?
        /// The identifier of the parent folder, empty at the account root. Kept so a name or path
        /// can be resolved against the folder tree.
        var parentIdentifier: String = ""
    }

    /// How many folders of one exact name Notes scripting lists in an account: directly in the
    /// account, and directly under a same-named parent folder there.
    struct AdoptionCounts: Equatable, Sendable {
        var flat: Int
        var nested: Int
    }

    struct Environment: Sendable {
        var isNotesRunning: @Sendable () async -> Bool
        /// Asks Notes to quit the way quitting by hand does. Throws when it cannot be asked.
        var quitNotes: @Sendable () async throws -> Void
        /// Relaunches Notes hidden, the way `open -g` does. Throws when it cannot be launched.
        var launchNotes: @Sendable () async throws -> Void
        /// The per-account sync totals read back after the relaunch, or throws when they cannot be read.
        var syncStatus: @Sendable () async throws -> [String: Int]
        /// Resolves each folder to verify, by identifier, name, or path, among the folders saved in
        /// the Notes database. Throws before Notes is quit when one is missing, ambiguous, or in
        /// another account than `account` names. The default environment has no database reader, so
        /// it refuses honestly instead of guessing.
        var resolveFolders: @Sendable (_ specs: [String], _ account: String?) async throws -> [FolderRecord] = { _, _ in
            throw NotesPrivate.Failure(
                code: "folder_resolution_unavailable",
                message:
                    "The folders to verify could not be read from the Notes database, so Notes was not quit. Check that the Notes database is readable, then try again.",
            )
        }
        /// How many folders of the exact name Notes scripting lists in the account, directly and
        /// under the parent, or nil when scripting cannot be read this time.
        var folderAdoptionCounts:
            @Sendable (_ account: String, _ name: String, _ parent: String?) async -> AdoptionCounts? = { _, _, _ in nil
            }
        var sleep: @Sendable (Duration) async throws -> Void

        static let live = Environment(
            isNotesRunning: {
                !NSRunningApplication.runningApplications(withBundleIdentifier: NotesUploadNudge.notesBundleID).isEmpty
            },
            quitNotes: {
                guard
                    let notes = NSRunningApplication.runningApplications(
                        withBundleIdentifier: NotesUploadNudge.notesBundleID
                    ).first
                else {
                    throw NotesPrivate.Failure(
                        code: "notes_not_running",
                        message: "Notes is not running, so there is nothing to relaunch."
                    )
                }
                guard notes.terminate() else {
                    throw NotesPrivate.Failure(
                        code: "notes_quit_refused",
                        message: "macOS refused to quit Notes, so it was not relaunched."
                    )
                }
            },
            launchNotes: {
                guard
                    let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: NotesUploadNudge.notesBundleID)
                else {
                    throw NotesPrivate.Failure(
                        code: "notes_not_found",
                        message: "The Notes app could not be found on this Mac, so it was not relaunched.",
                    )
                }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            },
            syncStatus: {
                let status = try await NotesPrivate.syncStatus(defaults: .standard)
                return status["total"] as? [String: Int] ?? [:]
            },
            resolveFolders: { specs, account in
                // A scripting identifier names the same saved folder by its database row, so it is
                // translated to the folder's UUID before the records are matched.
                var specs = specs
                let scripted = specs.filter { $0.lowercased().hasPrefix("x-coredata://") }
                if !scripted.isEmpty,
                    let mapped = try? await NotesService.shared.databaseIDMapper.uuids(forScriptIDs: scripted),
                    !mapped.isEmpty
                {
                    specs = specs.map { mapped[$0] ?? $0 }
                }
                let records = try await NotesService.shared.syncVerifyFolderRecords()
                return try NotesSyncPush.resolve(specs, account: account, in: records)
            },
            folderAdoptionCounts: { account, name, parent in
                guard
                    let fields = try? await AppleNotesScriptRunner().run(
                        NotesOrganizeScripts.source,
                        calling: NotesOrganizeScripts.folderAdoptionCounts(account: account, name: name, parent: parent)
                    ),
                    fields.count == 2, let flat = Int(fields[0]), let nested = Int(fields[1])
                else { return nil }
                return AdoptionCounts(flat: flat, nested: nested)
            },
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    /// The saved folders the specs name, in spec order, each once. A spec is a folder identifier
    /// (its UUID, as `notes_folders` returns it), an exact name, or a path such as `Parent/Child`,
    /// scoped to `account` when one is given. An identifier that no saved folder has, a name or path
    /// that matches none, several matches, and a folder in another account than the one given are
    /// each refused with their own code, before Notes is touched.
    static func resolve(_ specs: [String], account: String?, in records: [FolderRecord]) throws -> [FolderRecord] {
        let wantedAccount = account?.trimmingCharacters(in: .whitespacesAndNewlines)
        func inAccount(_ record: FolderRecord) -> Bool {
            guard let wantedAccount, !wantedAccount.isEmpty else { return true }
            return record.account.compare(wantedAccount, options: [.caseInsensitive, .diacriticInsensitive])
                == .orderedSame
        }
        func entries(of list: [FolderRecord]) -> [NotesFolderResolver.Entry] {
            list.map { NotesFolderResolver.Entry(id: $0.identifier, name: $0.name, parentID: $0.parentIdentifier) }
        }
        func failure(_ code: String, _ message: String) -> NotesPrivate.Failure {
            NotesPrivate.Failure(code: code, message: message)
        }
        var resolved: [FolderRecord] = []
        for raw in specs {
            let spec = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spec.isEmpty else {
                throw failure(
                    "invalid_verifyFolders",
                    "Each folder to verify must be a non-empty identifier, name, or path."
                )
            }
            let byID = records.filter { $0.identifier.caseInsensitiveCompare(spec) == .orderedSame }
            if !byID.isEmpty {
                guard let hit = byID.first(where: inAccount) else {
                    throw failure(
                        "folder_account_mismatch",
                        "Folder \(spec) is in account \(byID[0].account), not \(wantedAccount ?? ""). Nothing was relaunched."
                    )
                }
                if !resolved.contains(where: { $0.identifier.caseInsensitiveCompare(hit.identifier) == .orderedSame }) {
                    resolved.append(hit)
                }
                continue
            }
            if UUID(uuidString: spec) != nil {
                throw failure(
                    "folder_not_found",
                    "Folder \(spec) is not an active folder in the local Notes store. Nothing was relaunched; run notes_folders to list folder identifiers."
                )
            }
            let parts = spec.split(separator: "/", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
                throw failure("invalid_verifyFolders", "Folder path \(spec) has an empty part.")
            }
            let scoped = records.filter(inAccount)
            do {
                let found = try NotesFolderResolver.resolve(parts, in: entries(of: scoped))
                if let hit = scoped.first(where: { $0.identifier == found.id }) {
                    if !resolved.contains(where: {
                        $0.identifier.caseInsensitiveCompare(hit.identifier) == .orderedSame
                    }) {
                        resolved.append(hit)
                    }
                    continue
                }
                throw failure(
                    "folder_not_found",
                    "Folder \(spec) is not in the local Notes store. Nothing was relaunched."
                )
            } catch NotesFolderResolver.Failure.ambiguous(let candidates) {
                throw failure(
                    "folder_ambiguous",
                    "\(spec) matches more than one folder: \(candidates.joined(separator: ", ")). Give the full path or the folder's identifier. Nothing was relaunched."
                )
            } catch NotesFolderResolver.Failure.notFound {
                if let wantedAccount, !wantedAccount.isEmpty,
                    let foundElsewhere = try? NotesFolderResolver.resolve(parts, in: entries(of: records)),
                    let hit = records.first(where: { $0.identifier == foundElsewhere.id })
                {
                    throw failure(
                        "folder_account_mismatch",
                        "Folder \(spec) is in account \(hit.account), not \(wantedAccount). Nothing was relaunched."
                    )
                }
                throw failure(
                    "folder_not_found",
                    "Folder \(spec) is not an active folder in the local Notes store. Nothing was relaunched; run notes_folders to list folders."
                )
            }
        }
        return resolved
    }

    /// Polls Notes scripting, as the engine's check does, until the folder is listed by exact name in
    /// its account or under its parent, or `timeout` passes. The entry keeps saved, adopted, and
    /// uploaded apart, as the engine's does: a folder can be saved locally and still not adopted.
    private static func verifyFolder(
        _ folder: FolderRecord,
        timeout: Duration,
        pollInterval: Duration,
        environment: Environment
    ) async throws -> [String: Any] {
        var adopted = false
        var parentVerified: Bool? = folder.parent == nil ? nil : false
        var sawCounts = false
        var elapsed: Duration = .zero
        let step = pollInterval > .zero ? pollInterval : .milliseconds(500)
        while true {
            if let counts = await environment.folderAdoptionCounts(folder.account, folder.name, folder.parent) {
                sawCounts = true
                if folder.parent != nil { parentVerified = counts.nested > 0 }
                if counts.flat > 0 || counts.nested > 0 {
                    adopted = true
                    break
                }
            }
            if elapsed >= timeout { break }
            let pause = min(step, timeout - elapsed)
            try await environment.sleep(pause)
            elapsed += pause
        }
        let reason: String
        if adopted {
            reason = folder.parent != nil && parentVerified != true ? "adopted_parent_unverified" : "adopted"
        } else if sawCounts {
            reason = "not_adopted"
        } else {
            reason = "scripting_unavailable"
        }
        var entry: [String: Any] = [
            "identifier": folder.identifier,
            "name": folder.name,
            "account": folder.account,
            "parent": folder.parent ?? NSNull(),
            "saved": true,
            "adoptedByNotes": adopted,
            "uploadVerified": false,
            "verified": adopted,
            "reason": reason,
        ]
        entry["parentVerified"] = parentVerified.map { $0 as Any } ?? NSNull()
        return entry
    }

    /// Resolves any folders to verify in the database, refuses when Notes is not running, quits it and
    /// waits for it to be gone (never forcing it), relaunches it and waits for it to be running again,
    /// reads the sync status back, then checks each folder's adoption through scripting. Each wait is
    /// bounded by `timeout`. The result carries `uploadVerified: false`: a relaunch starts the sweep,
    /// it does not prove any upload finished.
    static func run(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(500),
        verifyFolders: [String] = [],
        account: String? = nil,
        environment: Environment
    ) async throws -> [String: Any] {
        var savedFolders: [FolderRecord] = []
        if !verifyFolders.isEmpty {
            do {
                savedFolders = try await environment.resolveFolders(verifyFolders, account)
            } catch let failure as NotesPrivate.Failure {
                throw failure
            } catch {
                throw NotesPrivate.Failure(
                    code: "folder_resolution_unavailable",
                    message:
                        "The folders to verify could not be read from the Notes database (\(error.localizedDescription)), so Notes was not quit. Check that the Notes database is readable, then try again.",
                )
            }
        }
        guard await environment.isNotesRunning() else {
            throw NotesPrivate.Failure(
                code: "notes_not_running",
                message:
                    "Notes is not running, so there is nothing to relaunch. Open Notes first; its launch uploads everything pending.",
            )
        }
        // Once Notes has been asked to quit, a cancelled call must not leave it quit: a phone
        // caller whose budget runs out cancels between the quit and the relaunch, and the
        // compensating relaunch below runs detached so the cancellation cannot stop it too.
        var quitAttempted = false
        // Set once the quit is confirmed and cleared by a successful relaunch:
        // between those two points Notes is closed, so any failure there —
        // cancellation or not — owes it one detached relaunch attempt.
        var quitConfirmed = false
        var relaunched = false
        do {
            quitAttempted = true
            try await environment.quitNotes()
            let quit = try await waitUntil(timeout: timeout, pollInterval: pollInterval, environment: environment) {
                !(await environment.isNotesRunning())
            }
            guard quit else {
                throw NotesPrivate.Failure(
                    code: "notes_did_not_quit",
                    message:
                        "Notes.app did not quit in time, so it was not forced and nothing was relaunched. Inspect Notes before retrying.",
                )
            }
            quitConfirmed = true
            try await environment.launchNotes()
            relaunched = true
            let launched = try await waitUntil(timeout: timeout, pollInterval: pollInterval, environment: environment) {
                await environment.isNotesRunning()
            }
            guard launched else {
                throw NotesPrivate.Failure(
                    code: "notes_did_not_launch",
                    message:
                        "Notes.app did not relaunch in time; pending changes were not scheduled for upload by a relaunch.",
                )
            }
            let totals = try await environment.syncStatus()
            var verification: [[String: Any]] = []
            var warnings: [String] = []
            for folder in savedFolders {
                let entry = try await verifyFolder(
                    folder,
                    timeout: timeout,
                    pollInterval: pollInterval,
                    environment: environment
                )
                verification.append(entry)
                if entry["adoptedByNotes"] as? Bool != true {
                    var warning =
                        "folder '\(folder.name)' (\(folder.identifier)) is saved in the local store "
                        + "but Notes.app did not show it in account '\(folder.account)' within \(Int(timeout.components.seconds))s"
                    if entry["reason"] as? String == "scripting_unavailable" {
                        warning += "; Notes scripting could not be read, so adoption could not be checked"
                    }
                    warning += "; quit and reopen Notes.app, then check again"
                    warnings.append(warning)
                }
            }
            let verificationFailed = !warnings.isEmpty
            var result: [String: Any] = [
                "status": verificationFailed ? "verification_failed" : "scheduled",
                "sweepStarted": true,
                "uploadVerified": false,
                "verified": !verificationFailed,
                "notesWasRunning": true,
                "notesRestarted": true,
                "syncStatus": totals,
                "warnings": warnings,
            ]
            if !savedFolders.isEmpty {
                result["folderVerification"] = verification
            }
            return result
        } catch is CancellationError {
            if quitAttempted && !relaunched {
                // Notes may still be in the middle of terminating when cancelled; relaunch
                // unconditionally so a cancelled sync push never leaves Notes closed.
                do {
                    try await Task.detached { try await environment.launchNotes() }.value
                } catch {
                    log.error(
                        "Relaunching Notes after a cancelled sync push failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            throw CancellationError()
        } catch {
            if quitConfirmed && !relaunched {
                // Notes is confirmed quit and the relaunch itself failed with
                // an ordinary error: one detached retry, then the original
                // error propagates. Without this the push could leave Notes
                // closed on any launch failure, not just cancellation.
                do {
                    try await Task.detached { try await environment.launchNotes() }.value
                } catch {
                    log.error(
                        "Relaunching Notes after a failed sync push relaunch failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            throw error
        }
    }

    /// Polls `condition`, sleeping `pollInterval` between checks, until it holds or `timeout` (counted in
    /// the sleeps taken, so tests with a stand-in clock end) passes. Returns whether it held.
    private static func waitUntil(
        timeout: Duration,
        pollInterval: Duration,
        environment: Environment,
        condition: @Sendable () async -> Bool
    ) async throws -> Bool {
        if await condition() { return true }
        let step = pollInterval > .zero ? pollInterval : .milliseconds(500)
        var elapsed: Duration = .zero
        while elapsed < timeout {
            let pause = min(step, timeout - elapsed)
            try await environment.sleep(pause)
            elapsed += pause
            if await condition() { return true }
        }
        return false
    }
}
