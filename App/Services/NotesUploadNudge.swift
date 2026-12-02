import AppKit
import Foundation
import OSLog

private let log = Logger.service("notes-upload")

/// Gets changes that iMCP wrote straight into the Notes database uploaded while Notes keeps running.
///
/// Notes decides what to upload from the upload state it holds in memory. A change written by another
/// process updates the database, not that memory, so Notes looks at the note, sees nothing new, and skips
/// it ("already pushed the latest version") until Notes is relaunched. A change that Notes saves itself does
/// upload, and it uploads the note as it is then, with the other process's edits. So after a burst of
/// database writes settles, this asks Notes, through its own scripting, to move each note that still waits to
/// upload into the folder it is already in. Nothing about the note changes, Notes comes to the front for none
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
        /// The ids of the notes that wait to upload, or nil when they can't be read.
        var pendingNoteIDs: @Sendable () async -> [String]?
        /// Moves each note into its own folder; returns the ids that Notes accepted.
        var touch: @Sendable ([String]) async -> [String]
        var sleep: @Sendable (Duration) async throws -> Void

        static let live = Environment(
            isNotesRunning: {
                !NSRunningApplication.runningApplications(withBundleIdentifier: NotesUploadNudge.notesBundleID).isEmpty
            },
            pendingNoteIDs: {
                guard NotesPrivate.isEnabled(defaults: .standard),
                    let result = try? await NotesPrivate.perform(.init(action: "sync.pending", args: [:]))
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

    /// Call after any write that goes into Notes' database from outside Notes. Each call restarts the quiet
    /// period, so a burst of writes gets one round.
    nonisolated func noteWritten() {
        Task { await self.schedule() }
    }

    func schedule() {
        guard enabled else { return }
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
            guard await environment.isNotesRunning(), let pending = await environment.pendingNoteIDs() else { return }
            // A note that no longer waits starts again with a clean count.
            attempts = attempts.filter { pending.contains($0.key) }
            let ids = Self.plan(notesRunning: true, pending: pending, attempts: attempts)
            guard !ids.isEmpty else { return }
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
