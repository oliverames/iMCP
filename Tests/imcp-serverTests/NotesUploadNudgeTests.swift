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
