import Foundation
import XCTest
import os

final class NotesRecoverTests: XCTestCase {
    private let id = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICNote/p123"

    // MARK: Fakes

    /// Returns each state in turn, then the last one again.
    private final class FakeReader: NotesAttachmentReading {
        private let states: [Result<NotesAttachmentState, Error>]
        private let reads = OSAllocatedUnfairLock(initialState: 0)
        init(_ states: [Result<NotesAttachmentState, Error>]) { self.states = states }
        var readCount: Int { reads.withLock { $0 } }
        func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
            let index = reads.withLock { value -> Int in
                defer { value += 1 }
                return value
            }
            return try states[min(index, states.count - 1)].get()
        }
    }

    /// Records the bridge's requests and answers like NotesShared would.
    private final class FakeBridge: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [NotesPrivate.Request] = []
        var requests: [NotesPrivate.Request] { lock.withLock { seen } }
        var actions: [String] { requests.map(\.action) }

        func callAsFunction(_ request: NotesPrivate.Request) async throws -> [String: Any] {
            lock.withLock { seen.append(request) }
            switch request.action {
            case "revision": return ["id": request.args["id"] as? String ?? "", "revision": "r1"]
            case "recover":
                return [
                    "id": request.args["id"] as? String ?? "", "title": "Plan", "folder": "Work",
                    "account": "iCloud", "attachmentMarksCleared": 0, "verified": true,
                ]
            default: return ["id": request.args["id"] as? String ?? "", "verified": true]
            }
        }
    }

    private struct NoRunner: NotesScriptRunning {
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] { [] }
    }

    private func row(_ id: String, marked: Bool = false) -> NotesAttachmentRow {
        NotesAttachmentRow(
            id: id,
            type: "public.png",
            name: "\(id).png",
            url: nil,
            summary: nil,
            mediaFiles: ["\(id).png"],
            markedForDeletion: marked
        )
    }

    private func state(trash: Bool = true, _ rows: [NotesAttachmentRow]) -> Result<NotesAttachmentState, Error> {
        .success(NotesAttachmentState(exists: true, inRecentlyDeleted: trash, rows: rows))
    }

    private func guarded(_ states: [Result<NotesAttachmentState, Error>]) -> (NotesAttachmentGuard, FakeReader, URL) {
        let reader = FakeReader(states)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recover-\(UUID().uuidString)")
        return (
            NotesAttachmentGuard(
                reader: reader,
                backups: NotesAttachmentBackupStore(root: folder),
                delays: [.zero],
                watchDelays: [.zero, .zero]
            ), reader, folder
        )
    }

    private func defaults(private privateOn: Bool = true, writes: Bool = true) -> UserDefaults {
        let suite = TestDefaults.suite(named: "NotesRecoverTests.\(UUID().uuidString)")!
        suite.set(privateOn, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: suite)
        return suite
    }

    private func recover(
        _ guardian: NotesAttachmentGuard,
        bridge: FakeBridge,
        to destination: NotesRecover.Destination = .accountDefault,
        settings: UserDefaults? = nil
    ) async throws -> NotesRecover.Outcome {
        try await NotesRecover.recover(
            scriptID: id,
            title: "Plan",
            to: destination,
            defaults: settings ?? defaults(),
            bridge: { try await bridge($0) },
            runner: NoRunner(),
            attachmentGuard: guardian
        )
    }

    // MARK: Gates

    func testItNeedsPrivateFeaturesAndTheChangeSetting() async throws {
        let (guardian, reader, _) = guarded([state([row("a")])])
        let bridge = FakeBridge()
        for (settings, code) in [
            (defaults(private: false), "private_disabled"), (defaults(writes: false), "writes_disabled"),
        ] {
            do {
                _ = try await recover(guardian, bridge: bridge, settings: settings)
                XCTFail("expected \(code)")
            } catch let failure as NotesPrivate.Failure {
                XCTAssertEqual(failure.code, code)
            }
        }
        XCTAssertTrue(bridge.requests.isEmpty)
        XCTAssertEqual(reader.readCount, 0)
    }

    func testItRefusesANoteThatIsNotInRecentlyDeleted() async throws {
        let (guardian, _, _) = guarded([state(trash: false, [row("a")])])
        let bridge = FakeBridge()
        do {
            _ = try await recover(guardian, bridge: bridge)
            XCTFail("expected a refusal")
        } catch let failure as NotesPrivate.Failure {
            XCTAssertEqual(failure.code, "not_in_recently_deleted")
        }
        XCTAssertTrue(bridge.requests.isEmpty)
    }

    func testItChangesNothingWhenTheDatabaseCannotBeRead() async throws {
        let (guardian, _, _) = guarded([.failure(NotesAttachmentGuardError(message: "no access"))])
        let bridge = FakeBridge()
        do {
            _ = try await recover(guardian, bridge: bridge)
            XCTFail("expected a refusal")
        } catch let failure as NotesPrivate.Failure {
            XCTAssertEqual(failure.code, "attachments_unreadable")
            XCTAssertTrue(failure.message.contains("nothing was changed"), failure.message)
        }
        XCTAssertTrue(bridge.requests.isEmpty)
    }

    // MARK: Recovering

    func testARecoverSavesTheRowsFirstAndAsksTheBridgeOnce() async throws {
        let rows = [row("a"), row("b")]
        let (guardian, _, folder) = guarded([state(rows)])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        let outcome = try await recover(
            guardian,
            bridge: bridge,
            to: NotesRecover.Destination(path: "Work", folderID: nil, account: "iCloud")
        )
        XCTAssertEqual(bridge.actions, ["recover"])
        XCTAssertEqual(bridge.requests[0].args["folder"] as? String, "Work")
        XCTAssertEqual(bridge.requests[0].args["account"] as? String, "iCloud")
        XCTAssertEqual(outcome.folder, "Work")
        XCTAssertEqual(outcome.marksClearedAgain, 0)
        XCTAssertTrue(outcome.verified)
        let backup = try XCTUnwrap(outcome.snapshot?.backup.path)
        XCTAssertTrue(backup.hasPrefix(folder.path), backup)
        XCTAssertTrue(try String(contentsOfFile: backup, encoding: .utf8).contains("b.png"))
        let shaped = NotesRecover.shape(outcome)
        XCTAssertEqual(shaped["attachmentsChecked"] as? Int, 2)
        XCTAssertEqual(shaped["recovered"] as? Bool, true)
    }

    func testAFolderIdGoesToTheBridgeAsAFolderId() async throws {
        let (guardian, _, folder) = guarded([state([row("a")])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        _ = try await recover(
            guardian,
            bridge: bridge,
            to: NotesRecover.Destination(path: nil, folderID: "x-coredata://ABC/ICFolder/p3", account: nil)
        )
        XCTAssertEqual(bridge.requests[0].args["folderID"] as? String, "x-coredata://ABC/ICFolder/p3")
        XCTAssertNil(bridge.requests[0].args["folder"])
    }

    func testAMarkThatComesBackIsClearedAgain() async throws {
        let rows = [row("a"), row("b")]
        // Check where the note is, save, then watch: marked, then clear.
        let (guardian, _, folder) = guarded([
            state(rows), state(rows), state([row("a"), row("b", marked: true)]), state(rows),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        let outcome = try await recover(guardian, bridge: bridge)
        XCTAssertEqual(bridge.actions, ["recover", "attachments.unmark"])
        XCTAssertEqual(outcome.marksClearedAgain, 1)
    }

    func testARowThatWasMarkedBeforeTheRecoverMustBeClearToo() async throws {
        let (guardian, _, folder) = guarded([
            state([row("a", marked: true)]), state([row("a", marked: true)]), state([row("a", marked: true)]),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        do {
            _ = try await recover(guardian, bridge: bridge)
            XCTFail("expected the mark to be reported")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("a.png is marked for deletion"),
                error.localizedDescription
            )
            XCTAssertTrue(error.localizedDescription.contains("don't quit Notes"), error.localizedDescription)
        }
        XCTAssertEqual(bridge.actions, ["recover", "attachments.unmark", "attachments.unmark"])
    }

    func testAMissingRowIsAnErrorThatNamesTheBackup() async throws {
        let (guardian, _, folder) = guarded([
            state([row("a"), row("b")]), state([row("a"), row("b")]), state([row("a")]),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        do {
            _ = try await recover(guardian, bridge: bridge)
            XCTFail("expected the loss to be reported")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("b.png is missing"), message)
            XCTAssertTrue(message.contains(folder.path), message)
        }
        XCTAssertEqual(bridge.actions, ["recover"])
    }

    // MARK: The tool

    func testTheToolFindsTheNotesAppIdOfAUUIDAndRecovers() async throws {
        let (guardian, _, folder) = guarded([state([row("a")])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = FakeBridge()
        let uuid = "6B2B2A52-1111-2222-3333-444455556666"
        let result = try await NotesRecover.run(
            arguments: ["id": uuid, "folder": "Work"],
            defaults: defaults(),
            bridge: { try await bridge($0) },
            runner: NoRunner(),
            attachmentGuard: guardian
        )
        XCTAssertEqual(bridge.actions, ["revision", "recover"])
        XCTAssertEqual(bridge.requests[1].args["id"] as? String, uuid)
        XCTAssertEqual(result["folder"] as? String, "Work")
        XCTAssertEqual(result["verified"] as? Bool, true)
    }

    func testTheToolRejectsAnUnknownArgument() async throws {
        let (guardian, _, _) = guarded([state([row("a")])])
        do {
            _ = try await NotesRecover.run(
                arguments: ["id": id, "force": true],
                defaults: defaults(),
                bridge: { try await FakeBridge()($0) },
                runner: NoRunner(),
                attachmentGuard: guardian
            )
            XCTFail("expected a refusal")
        } catch let failure as NotesPrivate.Failure {
            XCTAssertEqual(failure.code, "unknown_property")
        }
    }

    func testTheToolIsOfferedAsAWriteThatNeedsBothSettings() {
        XCTAssertTrue(NotesPrivate.isWrite(tool: NotesRecover.toolName, arguments: ["id": id]))
        let tool = NotesPrivateTools.recover(defaults: defaults())
        XCTAssertEqual(tool.name, "notes_recover")
        XCTAssertEqual(tool.annotations.readOnlyHint, false)
        XCTAssertTrue(tool.description.contains("Private Notes features"))
    }
}
