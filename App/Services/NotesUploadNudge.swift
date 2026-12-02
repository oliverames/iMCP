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
            guard !written.isEmpty, await environment.isNotesRunning(),
                let pending = await environment.pendingNoteIDs(written)
            else { return }
            // A note that no longer waits starts again with a clean count.
            attempts = attempts.filter { pending.contains($0.key) }
            let ids = Self.plan(notesRunning: true, pending: pending, attempts: attempts)
            guard !ids.isEmpty else {
                written.removeAll()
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
