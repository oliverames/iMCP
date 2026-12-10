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
        static let inboxID = "8F1B2C3D-0000-4000-8000-00000000AAAA"
        static let nestedID = "8F1B2C3D-0000-4000-8000-00000000BBBB"

        private let lock = NSLock()
        var running = true
        var quitsWhenAsked = true
        var launchesWhenAsked = true
        /// How many running checks after the quit still report Notes running, so a test can
        /// cancel the push between the quit and the relaunch.
        var quitVisibleAfterChecks = 0
        private var _checksAfterQuit = 0
        /// Whether a sleep throws CancellationError, as a cancelled caller's sleep does.
        var sleepCancelled = false
        var statusError: NotesPrivate.Failure?
        /// The folders saved in the stand-in database, as the engine's store fixtures hold them.
        var folders: [NotesSyncPush.FolderRecord] = [
            .init(
                identifier: "8F1B2C3D-0000-4000-8000-00000000AAAA",
                name: "Agent Inbox",
                account: "iCloud",
                parent: nil,
                parentIdentifier: ""
            ),
            .init(
                identifier: "8F1B2C3D-0000-4000-8000-00000000BBBB",
                name: "Drafts",
                account: "iCloud",
                parent: "Agent Inbox",
                parentIdentifier: "8F1B2C3D-0000-4000-8000-00000000AAAA"
            ),
            .init(
                identifier: "8F1B2C3D-0000-4000-8000-00000000CCCC",
                name: "Local",
                account: "On My Mac",
                parent: nil,
                parentIdentifier: ""
            ),
        ]
        /// What each scripting read answers, in order (the last repeats); nil reads as unavailable.
        var adoptionScript: [NotesSyncPush.AdoptionCounts?] = [.init(flat: 1, nested: 0)]
        private var _quitCalls = 0
        private var _launchCalls = 0
        private var _statusCalls = 0
        private var _adoptionCalls = 0
        private var _events: [String] = []

        var quitCalls: Int { lock.withLock { _quitCalls } }
        var launchCalls: Int { lock.withLock { _launchCalls } }
        var statusCalls: Int { lock.withLock { _statusCalls } }
        var adoptionCalls: Int { lock.withLock { _adoptionCalls } }
        var events: [String] { lock.withLock { _events } }

        private func nextAdoption() -> NotesSyncPush.AdoptionCounts? {
            lock.lock()
            defer { lock.unlock() }
            _adoptionCalls += 1
            guard !adoptionScript.isEmpty else { return nil }
            return adoptionScript.count == 1 ? adoptionScript[0] : adoptionScript.removeFirst()
        }

        private func record(_ event: String) { lock.withLock { _events.append(event) } }

        func environment() -> NotesSyncPush.Environment {
            .init(
                isNotesRunning: { [self] in
                    lock.withLock {
                        if _quitCalls > 0 {
                            _checksAfterQuit += 1
                            if _checksAfterQuit <= quitVisibleAfterChecks { return true }
                        }
                        return running
                    }
                },
                quitNotes: { [self] in
                    record("quit")
                    lock.withLock {
                        _quitCalls += 1
                        if quitsWhenAsked { running = false }
                    }
                },
                launchNotes: { [self] in
                    record("launch")
                    lock.withLock {
                        _launchCalls += 1
                        if launchesWhenAsked { running = true }
                    }
                },
                syncStatus: { [self] in
                    record("status")
                    lock.withLock { _statusCalls += 1 }
                    if let statusError { throw statusError }
                    return ["notes": 3, "uploadPending": 1]
                },
                resolveFolders: { [self] specs, account in
                    try NotesSyncPush.resolve(specs, account: account, in: folders)
                },
                folderAdoptionCounts: { [self] _, name, _ in
                    record("adopt:\(name)")
                    return nextAdoption()
                },
                sleep: { [self] _ in
                    if sleepCancelled { throw CancellationError() }
                }
            )
        }
    }

    private func syncPush(
        _ recorder: PushRecorder,
        verifyFolders: [String] = [],
        account: String? = nil,
        pollInterval: Duration = .milliseconds(500)
    ) async throws -> [String: Any] {
        try await NotesSyncPush.run(
            timeout: .milliseconds(30),
            pollInterval: pollInterval,
            verifyFolders: verifyFolders,
            account: account,
            environment: recorder.environment()
        )
    }

    private func onlyEntry(_ result: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap((result["folderVerification"] as? [[String: Any]])?.first)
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

    func testSyncPushCancelledAfterQuitStillRelaunchesNotes() async {
        // The quit only becomes visible after one running check, and the sleep in the quit
        // wait is cancelled, as a phone caller's budget running out cancels it.
        let recorder = PushRecorder()
        recorder.quitVisibleAfterChecks = 1
        recorder.sleepCancelled = true
        do {
            _ = try await syncPush(recorder)
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // expected
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.quitCalls, 1)
        // The compensating relaunch ran before the cancellation propagated.
        XCTAssertEqual(recorder.launchCalls, 1)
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

    func testSyncPushVerifyFolderConfirmedAfterRelaunchAndStatusReadback() async throws {
        let recorder = PushRecorder()
        let result = try await syncPush(recorder, verifyFolders: [PushRecorder.inboxID])
        XCTAssertEqual(result["status"] as? String, "scheduled")
        XCTAssertEqual(result["verified"] as? Bool, true)
        XCTAssertEqual(result["warnings"] as? [String], [])
        let entry = try onlyEntry(result)
        XCTAssertEqual(entry["identifier"] as? String, PushRecorder.inboxID)
        XCTAssertEqual(entry["name"] as? String, "Agent Inbox")
        XCTAssertEqual(entry["account"] as? String, "iCloud")
        XCTAssertTrue(entry["parent"] is NSNull)
        XCTAssertEqual(entry["saved"] as? Bool, true)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, true)
        XCTAssertTrue(entry["parentVerified"] is NSNull)
        XCTAssertEqual(entry["uploadVerified"] as? Bool, false)
        XCTAssertEqual(entry["verified"] as? Bool, true)
        XCTAssertEqual(entry["reason"] as? String, "adopted")
        // Adoption is read through scripting only after the relaunch and the status readback.
        XCTAssertEqual(recorder.events, ["quit", "launch", "status", "adopt:Agent Inbox"])
    }

    func testSyncPushVerifyFolderMissingIsRefusedBeforeNotesIsQuit() async {
        let recorder = PushRecorder()
        do {
            _ = try await syncPush(recorder, verifyFolders: ["8F1B2C3D-0000-4000-8000-000000009999"])
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "folder_not_found")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(recorder.quitCalls, 0)
        XCTAssertEqual(recorder.launchCalls, 0)
        XCTAssertEqual(recorder.adoptionCalls, 0)
    }

    func testSyncPushVerifyFolderAccountMismatchIsRefusedBeforeNotesIsQuit() async {
        for spec in [PushRecorder.inboxID, "Agent Inbox"] {
            let recorder = PushRecorder()
            do {
                _ = try await syncPush(recorder, verifyFolders: [spec], account: "On My Mac")
                XCTFail("expected a refusal for \(spec)")
            } catch let error as NotesPrivate.Failure {
                XCTAssertEqual(error.code, "folder_account_mismatch", spec)
            } catch { XCTFail("\(error)") }
            XCTAssertEqual(recorder.quitCalls, 0, spec)
            XCTAssertEqual(recorder.adoptionCalls, 0, spec)
        }
    }

    func testSyncPushRelaunchedButFolderNotAdoptedFailsVerificationAfterPolling() async throws {
        let recorder = PushRecorder()
        recorder.adoptionScript = [.init(flat: 0, nested: 0)]
        let result = try await syncPush(
            recorder,
            verifyFolders: [PushRecorder.inboxID],
            pollInterval: .milliseconds(10)
        )
        XCTAssertEqual(result["status"] as? String, "verification_failed")
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertEqual(result["sweepStarted"] as? Bool, true)
        let entry = try onlyEntry(result)
        XCTAssertEqual(entry["saved"] as? Bool, true)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, false)
        XCTAssertEqual(entry["verified"] as? Bool, false)
        XCTAssertEqual(entry["reason"] as? String, "not_adopted")
        XCTAssertEqual(entry["uploadVerified"] as? Bool, false)
        let warnings = try XCTUnwrap(result["warnings"] as? [String])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("Agent Inbox"), warnings[0])
        XCTAssertTrue(warnings[0].contains(PushRecorder.inboxID), warnings[0])
        // Polled until the timeout passed (30 ms at a 10 ms poll), not asked once.
        XCTAssertEqual(recorder.adoptionCalls, 4)
    }

    func testSyncPushVerifyFolderScriptingUnavailableIsNotAdoptedAndSaysSo() async throws {
        let recorder = PushRecorder()
        recorder.adoptionScript = [nil]
        let result = try await syncPush(
            recorder,
            verifyFolders: [PushRecorder.inboxID],
            pollInterval: .milliseconds(10)
        )
        XCTAssertEqual(result["status"] as? String, "verification_failed")
        XCTAssertEqual(result["verified"] as? Bool, false)
        let entry = try onlyEntry(result)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, false)
        XCTAssertEqual(entry["reason"] as? String, "scripting_unavailable")
        let warnings = try XCTUnwrap(result["warnings"] as? [String])
        XCTAssertTrue(warnings.first?.contains("scripting could not be read") == true, "\(warnings)")
        XCTAssertGreaterThan(recorder.adoptionCalls, 1)
    }

    func testSyncPushVerifyFolderAdoptedAfterPolling() async throws {
        let recorder = PushRecorder()
        recorder.adoptionScript = [.init(flat: 0, nested: 0), .init(flat: 1, nested: 0)]
        let result = try await syncPush(
            recorder,
            verifyFolders: [PushRecorder.inboxID],
            pollInterval: .milliseconds(10)
        )
        XCTAssertEqual(result["status"] as? String, "scheduled")
        let entry = try onlyEntry(result)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, true)
        XCTAssertEqual(entry["reason"] as? String, "adopted")
        XCTAssertEqual(recorder.adoptionCalls, 2)
    }

    func testSyncPushNestedFolderReportsParentVerification() async throws {
        let verifiedParent = PushRecorder()
        verifiedParent.adoptionScript = [.init(flat: 1, nested: 1)]
        let found = try await syncPush(verifiedParent, verifyFolders: [PushRecorder.nestedID])
        let entry = try onlyEntry(found)
        XCTAssertEqual(entry["parent"] as? String, "Agent Inbox")
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, true)
        XCTAssertEqual(entry["parentVerified"] as? Bool, true)
        XCTAssertEqual(entry["reason"] as? String, "adopted")

        let unverifiedParent = PushRecorder()
        unverifiedParent.adoptionScript = [.init(flat: 1, nested: 0)]
        let flatOnly = try await syncPush(unverifiedParent, verifyFolders: [PushRecorder.nestedID])
        XCTAssertEqual(flatOnly["status"] as? String, "scheduled")
        let flatEntry = try onlyEntry(flatOnly)
        XCTAssertEqual(flatEntry["adoptedByNotes"] as? Bool, true)
        XCTAssertEqual(flatEntry["parentVerified"] as? Bool, false)
        XCTAssertEqual(flatEntry["reason"] as? String, "adopted_parent_unverified")
    }

    func testVerifyFolderResolutionByNamePathAccountAndAmbiguity() throws {
        let records = PushRecorder().folders
        XCTAssertEqual(
            try NotesSyncPush.resolve(["Agent Inbox/Drafts"], account: nil, in: records).first?.identifier,
            PushRecorder.nestedID
        )
        XCTAssertEqual(
            try NotesSyncPush.resolve(["Drafts"], account: "icloud", in: records).first?.name,
            "Drafts"
        )
        XCTAssertThrowsError(try NotesSyncPush.resolve(["No Such Folder"], account: nil, in: records)) { error in
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "folder_not_found")
        }
        let duplicated = [
            NotesSyncPush.FolderRecord(
                identifier: "8F1B2C3D-0000-4000-8000-00000000DDDD",
                name: "Drafts",
                account: "iCloud",
                parent: nil,
                parentIdentifier: ""
            ),
            NotesSyncPush.FolderRecord(
                identifier: "8F1B2C3D-0000-4000-8000-00000000EEEE",
                name: "Drafts",
                account: "On My Mac",
                parent: nil,
                parentIdentifier: ""
            ),
        ]
        XCTAssertThrowsError(try NotesSyncPush.resolve(["Drafts"], account: nil, in: duplicated)) { error in
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "folder_ambiguous")
        }
        XCTAssertEqual(
            try NotesSyncPush.resolve(["Drafts"], account: "On My Mac", in: duplicated).first?.identifier,
            "8F1B2C3D-0000-4000-8000-00000000EEEE"
        )
    }

    func testFolderAdoptionScriptCountsExactNamesAndShowsNothing() throws {
        let call = NotesOrganizeScripts.folderAdoptionCounts(account: "iCloud", name: "Agent Inbox", parent: nil)
        XCTAssertEqual(call.parameters, [.string("iCloud"), .string("Agent Inbox"), .string("")])
        let source = NotesOrganizeScripts.source
        let start = try XCTUnwrap(source.range(of: "on folderAdoptionCounts(accountName, folderName, parentName)"))
        let end = try XCTUnwrap(
            source.range(of: "end folderAdoptionCounts", range: start.lowerBound ..< source.endIndex)
        )
        let handler = String(source[start.lowerBound ..< end.upperBound])
        XCTAssertTrue(handler.contains("considering case"), handler)
        XCTAssertTrue(handler.contains("(id of (container of candidate)) is (id of theAccount)"), handler)
        XCTAssertTrue(handler.contains("(id of (container of candidate)) is (id of parentFolder)"), handler)
        for word in ["activate", "reveal", "show ", "delete", "set name"] {
            XCTAssertFalse(handler.contains(word), "The script must not contain \(word)")
        }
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
