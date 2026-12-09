import Foundation
import MCP
import XCTest

/// These tests replace Notes, the database read, and the clock, so nothing real is asked of Notes.
final class NotesUploadNudgeTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _touched: [[String]] = []
        private var _pending: [String]?
        var running = true
        /// Notes that still wait after being touched, so a test can end the wait.
        var clearsAfterTouch = false

        init(pending: [String]?) { _pending = pending }

        var touched: [[String]] { lock.withLock { _touched } }
        var pending: [String]? { lock.withLock { _pending } }

        func touch(_ ids: [String]) -> [String] {
            lock.withLock {
                _touched.append(ids)
                if clearsAfterTouch { _pending = [] }
            }
            return ids
        }

        private var _asked: [[String]] = []
        /// What each pending read was limited to.
        var askedAbout: [[String]] { lock.withLock { _asked } }
        func asked(_ ids: [String]) { lock.withLock { _asked.append(ids) } }

        func environment() -> NotesUploadNudge.Environment {
            .init(
                isNotesRunning: { [self] in running },
                pendingNoteIDs: { [self] among in
                    asked(among)
                    return pending.map { $0.filter(among.contains) }
                },
                touch: { [self] in touch($0) },
                sleep: { try await Task.sleep(for: min($0, .milliseconds(5))) }
            )
        }
    }

    private func nudge(_ recorder: Recorder, enabled: Bool = true) -> NotesUploadNudge {
        NotesUploadNudge(
            environment: recorder.environment(),
            quietPeriod: .milliseconds(20),
            recheckPeriod: .milliseconds(5),
            enabled: enabled
        )
    }

    func testNothingIsAskedWhileNotesIsNotRunning() {
        XCTAssertEqual(NotesUploadNudge.plan(notesRunning: false, pending: ["a"], attempts: [:]), [])
        XCTAssertEqual(NotesUploadNudge.plan(notesRunning: true, pending: ["a", "b"], attempts: [:]), ["a", "b"])
    }

    func testANoteIsAskedAboutAFewTimesAtMost() {
        let limit = NotesUploadNudge.maxAttemptsPerNote
        XCTAssertEqual(
            NotesUploadNudge.plan(notesRunning: true, pending: ["a", "b"], attempts: ["a": limit - 1, "b": limit]),
            ["a"]
        )
    }

    func testABurstOfWritesGetsOneRound() async {
        let recorder = Recorder(pending: ["a", "b"])
        recorder.clearsAfterTouch = true
        let nudge = nudge(recorder)
        for _ in 0 ..< 5 { await nudge.schedule(ids: ["a", "b"]) }
        await nudge.settle()
        XCTAssertEqual(recorder.touched, [["a", "b"]])
        let rounds = await nudge.roundsRun
        XCTAssertEqual(rounds, 1)
    }

    func testNotesThatKeepWaitingAreAskedAboutAtMostThreeTimes() async {
        let recorder = Recorder(pending: ["a"])
        let nudge = nudge(recorder)
        await nudge.schedule(ids: ["a", "b"])
        await nudge.settle()
        XCTAssertEqual(recorder.touched.count, NotesUploadNudge.maxAttemptsPerNote)
    }

    func testNothingHappensWhenNotesIsClosedOrTheListCannotBeRead() async {
        let closed = Recorder(pending: ["a"])
        closed.running = false
        let one = nudge(closed)
        await one.schedule(ids: ["a"])
        await one.settle()
        XCTAssertTrue(closed.touched.isEmpty)

        let unreadable = Recorder(pending: nil)
        let two = nudge(unreadable)
        await two.schedule(ids: ["a"])
        await two.settle()
        XCTAssertTrue(unreadable.touched.isEmpty)
    }

    func testADisabledNudgeDoesNothing() async {
        let recorder = Recorder(pending: ["a"])
        let nudge = nudge(recorder, enabled: false)
        await nudge.schedule(ids: ["a", "b"])
        await nudge.settle()
        XCTAssertTrue(recorder.touched.isEmpty)
    }

    func testOnlyTheNotesThatIMCPWroteAreAskedAbout() async {
        // "c" waits to upload too, but iMCP did not write it.
        let recorder = Recorder(pending: ["a", "c"])
        recorder.clearsAfterTouch = true
        let nudge = nudge(recorder)
        await nudge.schedule(ids: ["a"])
        await nudge.settle()
        XCTAssertEqual(recorder.askedAbout.first, ["a"])
        XCTAssertEqual(recorder.touched, [["a"]])
    }

    func testAWriteThatNamesNoNoteNudgesNothing() async {
        let recorder = Recorder(pending: ["a"])
        let nudge = nudge(recorder)
        await nudge.schedule(ids: [])
        await nudge.settle()
        XCTAssertTrue(recorder.askedAbout.isEmpty)
        XCTAssertTrue(recorder.touched.isEmpty)
    }

    func testWrittenNoteIDsAreFoundInArgumentsAndResults() {
        let found = NotesUploadNudge.noteIDs(
            in: [
                ["note_uuid": "A", "notes": [["identifier": "B", "folderIdentifier": "F"]]] as [String: Any],
                Value.object(["result": .object(["identifier": .string("C"), "title": "x"])]),
            ] as [Any],
            keys: NotesUploadNudge.engineNoteKeys
        )
        XCTAssertEqual(Set(found), ["A", "B", "C"])
    }

    func testTheScriptMovesANoteIntoItsOwnFolderAndNothingElse() {
        let script = NotesUploadNudge.script
        XCTAssertTrue(script.contains("move theNote to (container of theNote)"))
        for word in ["delete", "set body", "set name", "activate", "show"] {
            XCTAssertFalse(script.contains(word), "The script must not \(word)")
        }
    }

    // MARK: - The explicit sync nudge

    /// A stand-in clock and Notes: pending reads come from a script (the last entry repeats, nil reads as
    /// unreadable), touches are recorded, and sleeps return at once — the nudge counts the durations it
    /// asked to sleep, so the fake clock decides how its waits end.
    private final class SyncRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var script: [[String]?]
        private var _touched: [[String]] = []
        private var _askedAbout: [[String]] = []
        private var _allAsks = 0
        var running = true

        init(script: [[String]?]) { self.script = script }

        var touched: [[String]] { lock.withLock { _touched } }
        var askedAbout: [[String]] { lock.withLock { _askedAbout } }
        var allAsks: Int { lock.withLock { _allAsks } }

        private func next() -> [String]? {
            lock.lock()
            defer { lock.unlock() }
            guard !script.isEmpty else { return [] }
            return script.count == 1 ? script[0] : script.removeFirst()
        }

        func environment() -> NotesUploadNudge.Environment {
            .init(
                isNotesRunning: { [self] in running },
                pendingNoteIDs: { [self] among in
                    lock.withLock { _askedAbout.append(among) }
                    return next()?.filter { among.contains($0) }
                },
                allPendingNoteIDs: { [self] in
                    lock.withLock { _allAsks += 1 }
                    return next()
                },
                touch: { [self] ids in
                    lock.withLock { _touched.append(ids) }
                    return ids
                },
                sleep: { _ in }
            )
        }
    }

    private func syncOptions(ids: [String]? = nil) -> NotesUploadNudge.SyncNudgeOptions {
        NotesUploadNudge.SyncNudgeOptions(
            ids: ids,
            timeout: .milliseconds(30),
            wait: .milliseconds(1),
            pollInterval: .milliseconds(10)
        )
    }

    func testSyncNudgeTouchesEveryPendingNoteThenWaitsUntilNoneWaits() async throws {
        let recorder = SyncRecorder(script: [["a", "b"], ["a", "b"], ["a"], []])
        let outcome = try await NotesUploadNudge.syncNudge(syncOptions(), environment: recorder.environment())
        XCTAssertEqual(outcome.status, NotesUploadNudge.SyncNudgeOutcome.uploaded)
        XCTAssertTrue(outcome.verified)
        XCTAssertEqual(outcome.touchedIDs, ["a", "b"])
        XCTAssertTrue(outcome.pendingIDs.isEmpty)
        XCTAssertEqual(recorder.touched, [["a", "b"], ["a", "b"], ["a"]])
        XCTAssertEqual(recorder.allAsks, 4)
    }

    func testSyncNudgeWithNothingPendingTouchesNothing() async throws {
        let recorder = SyncRecorder(script: [[]])
        let outcome = try await NotesUploadNudge.syncNudge(syncOptions(), environment: recorder.environment())
        XCTAssertEqual(outcome.status, NotesUploadNudge.SyncNudgeOutcome.noPending)
        XCTAssertTrue(outcome.verified)
        XCTAssertTrue(recorder.touched.isEmpty)
    }

    func testSyncNudgeTimesOutAndTouchesEachNoteAtMostThreeTimes() async throws {
        let recorder = SyncRecorder(script: [["a"]])
        let options = NotesUploadNudge.SyncNudgeOptions(
            ids: nil,
            timeout: .milliseconds(25),
            wait: .milliseconds(1),
            pollInterval: .milliseconds(8)
        )
        let outcome = try await NotesUploadNudge.syncNudge(options, environment: recorder.environment())
        XCTAssertEqual(outcome.status, NotesUploadNudge.SyncNudgeOutcome.timedOut)
        XCTAssertFalse(outcome.verified)
        XCTAssertEqual(outcome.pendingIDs, ["a"])
        XCTAssertEqual(outcome.touchedIDs, ["a"])
        XCTAssertEqual(recorder.touched.count, NotesUploadNudge.maxAttemptsPerNote)
    }

    func testSyncNudgeScopedToIDsAsksOnlyAboutThoseNotes() async throws {
        let recorder = SyncRecorder(script: [["a", "c"], ["a"], []])
        let outcome = try await NotesUploadNudge.syncNudge(
            syncOptions(ids: ["a", "b"]),
            environment: recorder.environment()
        )
        XCTAssertEqual(outcome.status, NotesUploadNudge.SyncNudgeOutcome.uploaded)
        XCTAssertEqual(recorder.allAsks, 0)
        XCTAssertEqual(recorder.askedAbout, [["a", "b"], ["a", "b"], ["a", "b"]])
        XCTAssertEqual(recorder.touched, [["a"], ["a"]])
    }

    func testSyncNudgeRefusesWhileNotesIsClosed() async {
        let recorder = SyncRecorder(script: [["a"]])
        recorder.running = false
        do {
            _ = try await NotesUploadNudge.syncNudge(syncOptions(), environment: recorder.environment())
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "notes_not_running")
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(recorder.touched.isEmpty)
        XCTAssertEqual(recorder.allAsks, 0)
    }

    func testSyncNudgeRefusesWhenPendingNotesCannotBeRead() async {
        let recorder = SyncRecorder(script: [nil])
        do {
            _ = try await NotesUploadNudge.syncNudge(syncOptions(), environment: recorder.environment())
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "sync_pending_unavailable")
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(recorder.touched.isEmpty)
    }

    // MARK: - The sync push

    private final class PushRecorder: @unchecked Sendable {
        private let lock = NSLock()
        var running = true
        var quitsWhenAsked = true
        var launchesWhenAsked = true
        var statusError: NotesPrivate.Failure?
        private var _quitCalls = 0
        private var _launchCalls = 0
        private var _statusCalls = 0

        var quitCalls: Int { lock.withLock { _quitCalls } }
        var launchCalls: Int { lock.withLock { _launchCalls } }
        var statusCalls: Int { lock.withLock { _statusCalls } }

        func environment() -> NotesSyncPush.Environment {
            .init(
                isNotesRunning: { [self] in lock.withLock { running } },
                quitNotes: { [self] in
                    lock.withLock {
                        _quitCalls += 1
                        if quitsWhenAsked { running = false }
                    }
                },
                launchNotes: { [self] in
                    lock.withLock {
                        _launchCalls += 1
                        if launchesWhenAsked { running = true }
                    }
                },
                syncStatus: { [self] in
                    lock.withLock { _statusCalls += 1 }
                    if let statusError { throw statusError }
                    return ["notes": 3, "uploadPending": 1]
                },
                sleep: { _ in }
            )
        }
    }

    private func syncPush(_ recorder: PushRecorder) async throws -> [String: Any] {
        try await NotesSyncPush.run(timeout: .milliseconds(30), environment: recorder.environment())
    }

    func testSyncPushQuitsRelaunchesAndReadsTheSyncStatusBack() async throws {
        let recorder = PushRecorder()
        let result = try await syncPush(recorder)
        XCTAssertEqual(result["status"] as? String, "scheduled")
        XCTAssertEqual(result["sweepStarted"] as? Bool, true)
        XCTAssertEqual(result["uploadVerified"] as? Bool, false)
        XCTAssertEqual(result["verified"] as? Bool, true)
        XCTAssertEqual(result["notesRestarted"] as? Bool, true)
        XCTAssertEqual((result["syncStatus"] as? [String: Int])?["uploadPending"], 1)
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.launchCalls, 1)
        XCTAssertEqual(recorder.statusCalls, 1)
    }

    func testSyncPushRefusesWhenNotesIsNotRunning() async {
        let recorder = PushRecorder()
        recorder.running = false
        do {
            _ = try await syncPush(recorder)
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "notes_not_running")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.quitCalls, 0)
        XCTAssertEqual(recorder.launchCalls, 0)
    }

    func testSyncPushNeverForcesNotesThatStayOpen() async {
        let recorder = PushRecorder()
        recorder.quitsWhenAsked = false
        do {
            _ = try await syncPush(recorder)
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "notes_did_not_quit")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.launchCalls, 0)
    }

    func testSyncPushReportsNotesThatDoNotRelaunch() async {
        let recorder = PushRecorder()
        recorder.launchesWhenAsked = false
        do {
            _ = try await syncPush(recorder)
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "notes_did_not_launch")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.statusCalls, 0)
    }

    func testSyncPushFailsWhenTheSyncStatusCannotBeReadAfterRelaunch() async {
        let recorder = PushRecorder()
        recorder.statusError = NotesPrivate.Failure(code: "sync_status_failed", message: "unreadable")
        do {
            _ = try await syncPush(recorder)
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "sync_status_failed")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.launchCalls, 1)
    }

    func testANotesLinkIsPassedOnAsItsIdentifier() {
        let ids = NotesUploadNudge.noteIDs(
            in: ["id": "notes://showNote?identifier=14B365B2-1332-427B-8ABF-DD530893CC4E"] as [String: Any],
            keys: ["id"]
        )
        XCTAssertEqual(ids, ["14B365B2-1332-427B-8ABF-DD530893CC4E"])
        XCTAssertEqual(NotesUploadNudge.normalized("x-coredata://A/ICNote/p1"), "x-coredata://A/ICNote/p1")
        XCTAssertEqual(NotesUploadNudge.normalized("notes://showNote"), "notes://showNote")
    }
}
