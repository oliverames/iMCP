import Foundation
import MCP
import XCTest
import os

final class NotesAttachmentTrashTests: XCTestCase {
    private let scriptID = "x-coredata://ABC/ICNote/p12"
    private let uuid = "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10"
    private let folder = "9B2E6D31-7A44-4C8F-8E0D-3C5A1F7B2D90"

    private final class Runner: NotesScriptRunning {
        private let calls = OSAllocatedUnfairLock(initialState: [String]())
        var names: [String] { calls.withLock { $0 } }
        let plain: String
        init(plain: String = "Plan\nline") { self.plain = plain }
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            calls.withLock { $0.append(subroutine.name) }
            switch subroutine.name {
            case "getNote":
                return [
                    "x-coredata://ABC/ICNote/p12", "Plan", "x-coredata://ABC/ICFolder/p3", "Work",
                    "2026-11-16T09:30:00", "2026-11-17T10:00:00", plain, "<div>Plan</div>", "false", "false", "1",
                    "iCloud",
                ]
            case "deleteNote": return ["x-coredata://ABC/ICNote/p12", "Plan"]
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
                mapper: FakeNotesIDMapper(uuidByScriptID: [scriptID: uuid]),
                runner: runner,
                attachmentGuard: NotesAttachmentGuard(
                    reader: Reader(states),
                    backups: NotesAttachmentBackupStore(root: backups),
                    delays: [.zero]
                )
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
            tool: "notesctl_preview_trash",
            arguments: ["note_uuid": .string(uuid), "folder_identifier": .string(folder)]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, true)
        XCTAssertEqual(envelope["exitCode"]?.intValue, 0)
        XCTAssertEqual(envelope["tool"]?.stringValue, "notesctl_preview_trash")
        let plan = try XCTUnwrap(envelope["result"]?.objectValue)
        XCTAssertEqual(plan["status"]?.stringValue, "planned")
        XCTAssertEqual(plan["attachments"]?.intValue, 1)
        XCTAssertEqual(plan["route"]?.stringValue, "notes_delete")
        XCTAssertEqual(
            plan["revisionBefore"]?.stringValue,
            NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")
        )
        XCTAssertEqual(answer?.isError, false)
    }

    func testANoteWithoutAttachmentsGoesToTheEngine() async throws {
        let (trash, runner, _) = trash([state(trash: false, [])])
        for (tool, arguments) in [
            ("notesctl_preview_trash", ["note_uuid": Value.string(uuid), "folder_identifier": .string(folder)]),
            (
                "notesctl_trash",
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
        let other = try await trash.intercept(tool: "notesctl_pin", arguments: [:])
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
            tool: "notesctl_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder),
                "revision_before": .string(NotesAttachmentTrash.tokenPrefix + NotesContentHash.hash(of: "Plan\nline")),
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, true)
        let receipt = try XCTUnwrap(envelope["result"]?.objectValue)
        XCTAssertEqual(receipt["status"]?.stringValue, "deleted")
        XCTAssertEqual(receipt["attachmentsPreserved"]?.boolValue, true)
        XCTAssertEqual(receipt["locationVerified"]?.boolValue, true)
        XCTAssertTrue(try XCTUnwrap(receipt["attachmentBackup"]?.stringValue).hasPrefix(backups.path))
        XCTAssertTrue(runner.names.contains("deleteNote"))
    }

    func testAStaleRevisionIsARevisionConflictAndDeletesNothing() async throws {
        let (trash, runner, backups) = trash([state(trash: false, [row("a")])])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notesctl_trash",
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
            tool: "notesctl_trash",
            arguments: [
                "note_uuid": .string(uuid), "folder_identifier": .string(folder), "revision_before": "automation-v1:x",
            ]
        )
        let envelope = try result(answer)
        XCTAssertEqual(envelope["succeeded"]?.boolValue, false)
        XCTAssertTrue(try XCTUnwrap(envelope["error"]?.stringValue).contains("Preview the trash again"))
        XCTAssertTrue(runner.names.isEmpty)
    }

    func testAnAttachmentLostByTheDeleteIsReportedAsAnError() async throws {
        let rows = [row("a")]
        // The snapshot, then the one read after the delete.
        let (trash, _, backups) = trash([state(trash: false, rows), state(trash: true, [row("a", marked: true)])])
        defer { try? FileManager.default.removeItem(at: backups) }
        let answer = try await trash.intercept(
            tool: "notesctl_trash",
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
            tool: "notesctl_preview_batch",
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
            tool: "notesctl_preview_batch",
            arguments: [
                "operation": "trash",
                "notes": [["identifier": .string(uuid), "folderIdentifier": .string(folder)]],
            ]
        )
        XCTAssertNil(plain)
        let move = try await trash.intercept(
            tool: "notesctl_preview_batch",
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
            tool: "notesctl_apply_batch",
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
            tool: "notesctl_apply_batch",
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
}
