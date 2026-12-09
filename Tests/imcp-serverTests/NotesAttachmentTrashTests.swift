import Foundation
import MCP
import XCTest
import os

final class NotesAttachmentTrashTests: XCTestCase {
    private let scriptID = "x-coredata://ABC/ICNote/p12"
    private let uuid = "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10"
    private let folder = "9B2E6D31-7A44-4C8F-8E0D-3C5A1F7B2D90"
    private let archive = "521DD43B-6E0A-4F7C-9D2B-8A1C3E5F7B90"

    private final class Runner: NotesScriptRunning {
        private let calls = OSAllocatedUnfairLock(initialState: [String]())
        var names: [String] { calls.withLock { $0 } }
        let plain: String
        init(plain: String = "Plan\nline") { self.plain = plain }
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            // After a move, the note is in Archive.
            let moved = calls.withLock { $0.contains("moveNote") }
            calls.withLock { $0.append(subroutine.name) }
            switch subroutine.name {
            case "getNote":
                return [
                    "x-coredata://ABC/ICNote/p12", "Plan",
                    moved ? "x-coredata://ABC/ICFolder/p4" : "x-coredata://ABC/ICFolder/p3", moved ? "Archive" : "Work",
                    "2026-11-16T09:30:00", "2026-11-17T10:00:00", plain, "<div>Plan</div>", "false", "false", "1",
                    "iCloud",
                ]
            case "deleteNote": return ["x-coredata://ABC/ICNote/p12", "Plan"]
            case "moveNote": return ["x-coredata://ABC/ICNote/p12", "Plan", "Archive"]
            default: return []
            }
        }
    }

    /// Answers with each state in turn, then the last one again.
    private final class Reader: NotesAttachmentReading {
        private let states: [NotesAttachmentState]
        private let reads = OSAllocatedUnfairLock(initialState: 0)
        init(_ states: [NotesAttachmentState]) { self.states = states }
        func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
            let index = reads.withLock { value -> Int in
                defer { value += 1 }
                return value
            }
            return states[min(index, states.count - 1)]
        }
    }

    private func row(_ id: String, marked: Bool = false) -> NotesAttachmentRow {
        NotesAttachmentRow(
            id: id,
            type: "public.png",
            name: "\(id).png",
            url: nil,
            summary: nil,
            mediaFiles: [],
            markedForDeletion: marked
        )
    }

    private func state(trash: Bool, _ rows: [NotesAttachmentRow]) -> NotesAttachmentState {
        NotesAttachmentState(exists: true, inRecentlyDeleted: trash, rows: rows)
    }

    private func trash(_ states: [NotesAttachmentState], runner: Runner = Runner()) -> (
        NotesAttachmentTrash, Runner, URL
    ) {
        let backups = FileManager.default.temporaryDirectory.appendingPathComponent("trash-\(UUID().uuidString)")
        return (
            NotesAttachmentTrash(
                mapper: FakeNotesIDMapper(uuidByScriptID: [
                    scriptID: uuid, "x-coredata://ABC/ICFolder/p3": folder, "x-coredata://ABC/ICFolder/p4": archive,
                ]),
                runner: runner,
                attachmentGuard: NotesAttachmentGuard(
                    reader: Reader(states),
                    backups: NotesAttachmentBackupStore(root: backups),
                    delays: [.zero]
                ),
                widgetMetaKey: "test.notes/ui"
            ), runner, backups
        )
    }

    private func result(_ result: EngineResult?) throws -> [String: Value] {
        try XCTUnwrap(result?.structuredContent?.objectValue)
    }

    // MARK: Previews

    func testAPreviewOfANoteWithAttachmentsDescribesTheTrashAndGivesARevision() async throws {
        let (trash, _, _) = trash([state(trash: false, [row("a")])])
        let answer = try await trash.intercept(
            tool: "notes_preview_trash",
            arguments: ["note_uuid": .string(uuid), "folder_identifier": .string(folder)]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, true)
        XCTAssertEqual(envelope["exitCode"]?.intValue, 0)
        XCTAssertEqual(envelope["tool"]?.stringValue, "notes_preview_trash")
        let plan = try XCTUnwrap(envelope["result"]?.objectValue)
        XCTAssertEqual(plan["status"]?.stringValue, "planned")
        XCTAssertEqual(plan["attachments"]?.intValue, 1)
        XCTAssertEqual(plan["route"]?.stringValue, "notes_delete")
        XCTAssertEqual(
            plan["revisionBefore"]?.stringValue,
            NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")
        )
        XCTAssertEqual(answer?.isError, false)
        // The widget gets the engine's hints: a note row profile and the note itself, so it draws the note card.
        XCTAssertEqual(envelope["profile"]?.stringValue, "noteRows")
        let hints = try XCTUnwrap(answer?.meta?["test.notes/ui"]?.objectValue)
        XCTAssertEqual(hints["profile"]?.stringValue, "noteRows")
        let card = try XCTUnwrap(hints["note"]?.objectValue)
        XCTAssertEqual(card["identifier"]?.stringValue, uuid)
        XCTAssertNotNil(card["markdown"]?.stringValue)
    }

    func testANoteWithoutAttachmentsGoesToTheEngine() async throws {
        let (trash, runner, _) = trash([state(trash: false, [])])
        for (tool, arguments) in [
            ("notes_preview_trash", ["note_uuid": Value.string(uuid), "folder_identifier": .string(folder)]),
            (
                "notes_trash",
                [
                    "note_uuid": .string(uuid), "folder_identifier": .string(folder),
                    "revision_before": "automation-v1:abc",
                ]
            ),
        ] {
            let answer = try await trash.intercept(tool: tool, arguments: arguments)
            XCTAssertNil(answer, tool)
        }
        XCTAssertTrue(runner.names.isEmpty)
        let other = try await trash.intercept(tool: "notes_pin_by_uuid", arguments: [:])
        XCTAssertNil(other)
    }

    // MARK: Trashing

    func testATrashWithOurRevisionUsesNotesOwnDeleteAndChecksTheAttachments() async throws {
        let rows = [row("a")]
        // Where the note is, the snapshot, one check after the delete, then where it is now.
        let (trash, runner, backups) = trash([
            state(trash: false, rows), state(trash: false, rows), state(trash: true, rows), state(trash: true, rows),
        ])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notes_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder),
                "revision_before": .string(NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")),
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, true)
        let receipt = try XCTUnwrap(envelope["result"]?.objectValue)
        XCTAssertEqual(receipt["status"]?.stringValue, "deleted")
        XCTAssertNil(receipt["attachmentsPreserved"])
        XCTAssertNotNil(receipt["attachmentsCheckedAt"]?.stringValue)
        XCTAssertTrue(try XCTUnwrap(receipt["attachmentsCheck"]?.stringValue).contains("notes_recover"))
        XCTAssertEqual(receipt["locationVerified"]?.boolValue, true)
        XCTAssertTrue(try XCTUnwrap(receipt["attachmentBackup"]?.stringValue).hasPrefix(backups.path))
        XCTAssertTrue(runner.names.contains("deleteNote"))
    }

    func testAStaleRevisionIsARevisionConflictAndDeletesNothing() async throws {
        let (trash, runner, backups) = trash([state(trash: false, [row("a")])])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notes_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder),
                "revision_before": .string(NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "older")),
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, false)
        XCTAssertEqual(envelope["result"]?.objectValue?["code"]?.stringValue, "revision_conflict")
        XCTAssertFalse(runner.names.contains("deleteNote"))
    }

    func testAnEngineRevisionForANoteThatHasAttachmentsNowAsksForANewPreview() async throws {
        let (trash, runner, _) = trash([state(trash: false, [row("a")])])
        let answer = try await trash.intercept(
            tool: "notes_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder), "revision_before": "automation-v1:x",
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, false)
        XCTAssertTrue(try XCTUnwrap(envelope["error"]?.stringValue).contains("Preview the change again"))
        XCTAssertTrue(runner.names.isEmpty)
    }

    func testAnAttachmentLostByTheDeleteIsReportedAsAnError() async throws {
        let rows = [row("a")]
        // The snapshot, then the one read after the delete.
        let (trash, _, backups) = trash([state(trash: false, rows), state(trash: true, [row("a", marked: true)])])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notes_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder),
                "revision_before": .string(NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")),
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, false)
        XCTAssertEqual(envelope["result"]?.objectValue?["code"]?.stringValue, "attachments_lost")
        XCTAssertTrue(try XCTUnwrap(envelope["error"]?.stringValue).contains("a.png is marked for deletion"))
    }

    // MARK: Batches

    func testABatchPreviewWithANoteThatHasAttachmentsListsItemsForTheApplyStep() async throws {
        let (trash, _, _) = trash([state(trash: false, [row("a")])])
        let answer = try await trash.intercept(
            tool: "notes_preview_batch",
            arguments: [
                "operation": "trash",
                "notes": [["identifier": .string(uuid), "folderIdentifier": .string(folder)]],
            ]
        )
        let report = try XCTUnwrap(try result(answer)["result"]?.objectValue)
        XCTAssertEqual(report["status"]?.stringValue, "planned")
        XCTAssertEqual(report["operation"]?.stringValue, "trash")
        XCTAssertEqual(report["succeeded"]?.intValue, 1)
        let item = try XCTUnwrap(report["items"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(item["identifier"]?.stringValue, uuid)
        XCTAssertEqual(item["ifFolderIdentifier"]?.stringValue, folder)
        XCTAssertTrue(try XCTUnwrap(item["ifRevision"]?.stringValue).hasPrefix(NotesAttachmentTrash.tokenPrefix))
    }

    func testABatchWithoutAttachmentsAndAMoveGoToTheEngine() async throws {
        let (trash, _, _) = trash([state(trash: false, [])])
        let plain = try await trash.intercept(
            tool: "notes_preview_batch",
            arguments: [
                "operation": "trash",
                "notes": [["identifier": .string(uuid), "folderIdentifier": .string(folder)]],
            ]
        )
        XCTAssertNil(plain)
        let move = try await trash.intercept(
            tool: "notes_preview_batch",
            arguments: [
                "operation": "move", "folder": .string(folder),
                "notes": [["identifier": .string(uuid), "folderIdentifier": .string(folder)]],
            ]
        )
        XCTAssertNil(move)
    }

    func testABatchApplyOfOurItemsTrashesEachNoteWithNotesOwnDelete() async throws {
        let rows = [row("a")]
        let (trash, runner, backups) = trash([
            state(trash: false, rows), state(trash: false, rows), state(trash: true, rows), state(trash: true, rows),
        ])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notes_apply_batch",
            arguments: [
                "operation": "trash",
                "items": [
                    [
                        "identifier": .string(uuid),
                        "ifRevision": .string(
                            NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")
                        ),
                        "ifFolderIdentifier": .string(folder),
                    ]
                ],
            ]
        )
        let report = try XCTUnwrap(try result(answer)["result"]?.objectValue)
        XCTAssertEqual(report["status"]?.stringValue, "completed")
        XCTAssertEqual(report["succeeded"]?.intValue, 1)
        XCTAssertEqual(report["failed"]?.intValue, 0)
        let receipt = try XCTUnwrap(report["results"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(receipt["status"]?.stringValue, "deleted")
        XCTAssertTrue(runner.names.contains("deleteNote"))
    }

    func testABatchApplyMixingRoutesAsksForANewPreview() async throws {
        let (trash, runner, _) = trash([state(trash: false, [row("a")])])
        let answer = try await trash.intercept(
            tool: "notes_apply_batch",
            arguments: [
                "operation": "trash",
                "items": [
                    [
                        "identifier": .string(uuid), "ifRevision": .string(NotesAttachmentTrash.tokenPrefix + "x"),
                        "ifFolderIdentifier": .string(folder),
                    ],
                    [
                        "identifier": "1A3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10", "ifRevision": "automation-v1:x",
                        "ifFolderIdentifier": .string(folder),
                    ],
                ],
            ]
        )
        XCTAssertEqual(try result(answer)["succeeded"]?.boolValue, false)
        XCTAssertTrue(runner.names.isEmpty)
    }

    // MARK: Moves and other routes

    func testAMoveOfANoteWithAttachmentsIsPlannedAndAppliedWithNotesMoveCode() async throws {
        let rows = [row("a")]
        let (trash, runner, backups) = trash([state(trash: false, rows)])
        defer { try? FileManager.default.removeItem(at: backups) }
        let preview = try await trash.intercept(
            tool: "notes_move_reviewed",
            arguments: [
                "note_id": .string(uuid), "folder": .string(folder), "folder_identifier": .string(folder),
                "dry_run": true,
            ]
        )
        let plan = try XCTUnwrap(try result(preview)["result"]?.objectValue)
        XCTAssertEqual(plan["status"]?.stringValue, "planned")
        XCTAssertEqual(plan["route"]?.stringValue, "notes_move")
        let token = try XCTUnwrap(plan["revisionBefore"]?.stringValue)
        XCTAssertEqual(token, NotesAttachmentTrash.moveTokenPrefix + NotesContentHash.hash(of: "Plan\nline"))
        XCTAssertFalse(runner.names.contains("moveNote"))

        let applied = try await trash.intercept(
            tool: "notes_move_reviewed",
            arguments: [
                "note_id": .string(uuid), "folder": .string(folder), "folder_identifier": .string(folder),
                "revision_before": .string(token),
            ]
        )
        let receipt = try XCTUnwrap(try result(applied)["result"]?.objectValue)
        XCTAssertEqual(receipt["status"]?.stringValue, "moved")
        XCTAssertEqual(receipt["attachmentsChecked"]?.intValue, 1)
        // The receipt names the folder the note is in now, and the one it left.
        XCTAssertEqual(plan["folderIdentifier"]?.stringValue, folder)
        XCTAssertNil(plan["previousFolderIdentifier"])
        XCTAssertEqual(receipt["folderIdentifier"]?.stringValue, archive)
        XCTAssertEqual(receipt["previousFolderIdentifier"]?.stringValue, folder)
        XCTAssertEqual(receipt["folderScriptIdentifier"]?.stringValue, "x-coredata://ABC/ICFolder/p4")
        XCTAssertTrue(runner.names.contains("moveNote"))
    }

    func testAMoveOfANoteWithoutAttachmentsGoesToTheEngine() async throws {
        let (trash, runner, _) = trash([state(trash: false, [])])
        let answer = try await trash.intercept(
            tool: "notes_move_reviewed",
            arguments: ["note_id": .string(uuid), "folder": .string(folder), "dry_run": true]
        )
        XCTAssertNil(answer)
        XCTAssertTrue(runner.names.isEmpty)
    }

    func testRoutesAroundTheGuardsAreRefusedForANoteWithAttachments() async throws {
        let (trash, runner, _) = trash([state(trash: true, [row("a")])])
        let wrapped = try await trash.intercept(
            tool: "notes_workspace_mutate",
            arguments: [
                "operationId": "op-000000000001", "tool": "notes_trash",
                "arguments": ["note_uuid": .string(uuid), "revision_before": "automation-v1:x"],
            ]
        )
        XCTAssertEqual(try result(wrapped)["result"]?.objectValue?["code"]?.stringValue, "attachments_at_risk")
        let run = try await trash.intercept(tool: "notes_run", arguments: ["args": ["move", .string(uuid), "Work"]])
        XCTAssertEqual(try result(run)["succeeded"]?.boolValue, false)
        let dryRun = try await trash.intercept(
            tool: "notes_run",
            arguments: ["args": ["move", .string(uuid), "Work", "--dry-run"]]
        )
        XCTAssertNil(dryRun)
        // rmfolder deletes only an empty folder, so the engine's own check decides.
        let folderDelete = try await trash.intercept(tool: "notes_cli", arguments: ["args": ["rmfolder", "Old"]])
        XCTAssertNil(folderDelete)
        let pin = try await trash.intercept(
            tool: "notes_workspace_mutate",
            arguments: ["operationId": "op-000000000002", "tool": "notes_pin_by_uuid", "arguments": [:]]
        )
        XCTAssertNil(pin)
        XCTAssertTrue(runner.names.isEmpty)
    }

    // MARK: The guard

    /// Answers each result in turn, then the last one again.
    private final class ResultReader: NotesAttachmentReading {
        private let results: [Result<NotesAttachmentState, Error>]
        private let reads = OSAllocatedUnfairLock(initialState: 0)
        init(_ results: [Result<NotesAttachmentState, Error>]) { self.results = results }
        func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
            let index = reads.withLock { value -> Int in
                defer { value += 1 }
                return value
            }
            return try results[min(index, results.count - 1)].get()
        }
    }

    private let unreadable = Result<NotesAttachmentState, Error>.failure(
        NotesAttachmentGuardError(message: "authorization denied")
    )

    private func makeGuard(
        _ results: [Result<NotesAttachmentState, Error>],
        reads: Int = 1,
        unmark: NotesAttachmentGuard.Unmark? = nil
    ) -> (NotesAttachmentGuard, URL) {
        let backups = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString)")
        let delays = Array(repeating: Duration.zero, count: reads)
        return (
            NotesAttachmentGuard(
                reader: ResultReader(results),
                backups: NotesAttachmentBackupStore(root: backups),
                delays: delays,
                watchDelays: delays,
                trashWatchDelays: delays,
                unmark: unmark
            ), backups
        )
    }

    func testAnUnreadableDatabaseRefusesANoteWithAttachmentsAndPassesOneWithout() async throws {
        let (guarded, _) = makeGuard([unreadable])
        for count in [2, nil] as [Int?] {
            do {
                _ = try await guarded.snapshot(
                    scriptID: scriptID,
                    title: "Plan",
                    action: "trash",
                    scriptAttachmentCount: count
                )
                XCTFail("expected a refusal")
            } catch {
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("Full Disk Access"), message)
                XCTAssertTrue(message.contains("nothing was changed"), message)
            }
        }
        let none = try await guarded.snapshot(
            scriptID: scriptID,
            title: "Plan",
            action: "trash",
            scriptAttachmentCount: 0
        )
        XCTAssertNil(none)
    }

    func testAFinalReadThatFailsIsAWarningNotASuccess() async throws {
        let rows = [row("a")]
        let (guarded, backups) = makeGuard([.success(state(trash: false, rows)), unreadable], reads: 2)
        defer { try? FileManager.default.removeItem(at: backups) }
        let taken = try await guarded.snapshot(
            scriptID: scriptID,
            title: "Plan",
            action: "move",
            scriptAttachmentCount: 1
        )
        let snapshot = try XCTUnwrap(taken)
        let warning = try await guarded.verify(snapshot, title: "Plan", action: "Moving")
        XCTAssertTrue(try XCTUnwrap(warning).contains("unverified"))
        let settled = try await guarded.settle(snapshot, title: "Plan", action: "Recovering") {}
        XCTAssertTrue(try XCTUnwrap(settled.warning).contains("was carried out"))
    }

    func testTheTrashWatchClearsMarksAndStopsWhenTheNoteLeavesRecentlyDeleted() async throws {
        let cleared = OSAllocatedUnfairLock(initialState: [String]())
        let (guarded, backups) = makeGuard(
            [
                .success(state(trash: true, [row("a", marked: true)])),
                unreadable,
                .success(state(trash: true, [row("a")])),
                .success(state(trash: true, [row("a", marked: true)])),
                .success(state(trash: false, [row("a")])),
            ],
            reads: 8,
            unmark: { id in cleared.withLock { $0.append(id) } }
        )
        defer { try? FileManager.default.removeItem(at: backups) }
        let snapshot = NotesAttachmentSnapshot(scriptID: scriptID, rows: [row("a")], backup: backups)
        let report = await guarded.watchTrashed(snapshot)
        XCTAssertEqual(report.ending, .leftRecentlyDeleted)
        XCTAssertEqual(report.marksCleared, 2)
        XCTAssertEqual(report.failedReads, 1)
        XCTAssertEqual(cleared.withLock { $0 }, [scriptID, scriptID])
        XCTAssertEqual(guarded.startTrashWatch(snapshot, title: "Plan").watchSeconds, 0)
    }

    func testTheTrashWatchStopsWhenTheNoteIsGoneOrLosesARow() async {
        let snapshot = NotesAttachmentSnapshot(scriptID: scriptID, rows: [row("a")], backup: URL(fileURLWithPath: "/"))
        let (gone, _) = makeGuard([.success(NotesAttachmentState(exists: false, inRecentlyDeleted: false, rows: []))])
        let ended = await gone.watchTrashed(snapshot)
        XCTAssertEqual(ended.ending, .gone)
        let (lost, _) = makeGuard([.success(state(trash: true, []))], reads: 3)
        let missing = await lost.watchTrashed(snapshot)
        XCTAssertEqual(missing.ending, .attachmentMissing)
        XCTAssertEqual(missing.missing, ["a.png is missing"])
        // Without a way to clear marks, no watch starts.
        XCTAssertNil(lost.startTrashWatch(snapshot, title: "Plan").watchSeconds)
    }
}
