import Foundation
import JSONSchema
import XCTest

final class NotesWorkspaceTests: XCTestCase {
    // MARK: - Helpers

    private func day(_ year: Int, _ month: Int, _ dayOfMonth: Int) -> Date {
        Calendar.current.startOfDay(
            for: Calendar.current.date(from: DateComponents(year: year, month: month, day: dayOfMonth))!
        )
    }

    private func journalFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-workspace-journal-\(UUID().uuidString).json")
    }

    private func candidate(
        _ id: String,
        pk: Int? = nil,
        title: String = "",
        snippet: String? = nil,
        created: Date? = nil,
        modified: Date? = nil,
        pinned: Bool = false,
        locked: Bool = false,
        deleted: Bool = false
    ) -> WorkspaceCandidate {
        WorkspaceCandidate(
            identifier: id,
            pk: pk,
            title: title,
            snippet: snippet,
            created: created,
            modified: modified,
            isPinned: pinned,
            isLocked: locked,
            isRecentlyDeleted: deleted
        )
    }

    // MARK: - Journal

    func testJournalBeginFinishReplayConflictAndInProgress() throws {
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let first = try store.begin(operationID: "operation-0001", digest: "aaa", tool: "notes_pin", started: 1)
        XCTAssertEqual(first, .started)
        // While running, the same change reads as in progress.
        XCTAssertEqual(
            try store.begin(operationID: "operation-0001", digest: "aaa", tool: "notes_pin", started: 2),
            .inProgress
        )
        // A different change under the same ID conflicts.
        XCTAssertEqual(
            try store.begin(operationID: "operation-0001", digest: "bbb", tool: "notes_pin", started: 2),
            .conflict
        )
        try store.finish(
            operationID: "operation-0001",
            digest: "aaa",
            result: .object(["done": .bool(true)]),
            isError: false
        )
        XCTAssertEqual(
            try store.begin(operationID: "operation-0001", digest: "aaa", tool: "notes_pin", started: 3),
            .replay(.object(["done": .bool(true)]), isError: false)
        )
        // A finish under a stale digest records nothing.
        try store.finish(operationID: "operation-0001", digest: "zzz", result: .null, isError: false)
        XCTAssertEqual(store.entries().first?.result, .object(["done": .bool(true)]))
    }

    func testJournalAbandonFreesTheIDAndPersists() throws {
        let file = journalFile()
        let store = NotesWorkspaceJournalStore(file: file)
        _ = try store.begin(operationID: "operation-0002", digest: "aaa", tool: "notes_pin", started: 1)
        try store.abandon(operationID: "operation-0002", digest: "aaa")
        XCTAssertEqual(
            try store.begin(operationID: "operation-0002", digest: "ccc", tool: "notes_pin", started: 2),
            .started
        )
        // A new store over the same file sees the same journal.
        let reloaded = NotesWorkspaceJournalStore(file: file)
        XCTAssertEqual(reloaded.entries().map(\.operationID), ["operation-0002"])
        XCTAssertEqual(reloaded.entries().first?.digest, "ccc")
    }

    func testJournalEvictsOldestPastOneHundred() throws {
        let store = NotesWorkspaceJournalStore(file: journalFile())
        for number in 0 ... 100 {
            _ = try store.begin(
                operationID: String(format: "operation-%04d", number),
                digest: "d",
                tool: "notes_pin",
                started: Double(number)
            )
        }
        XCTAssertEqual(store.entries().count, NotesWorkspaceJournalStore.maximumEntries)
        XCTAssertEqual(store.entries().first?.operationID, "operation-0001")
        // The evicted ID is free again.
        XCTAssertEqual(
            try store.begin(operationID: "operation-0000", digest: "new", tool: "notes_pin", started: 200),
            .started
        )
    }

    func testOperationIDValidation() {
        XCTAssertTrue(workspaceOperationIDIsValid("abcdefghijkl"))
        XCTAssertTrue(workspaceOperationIDIsValid("A1_-bcdefghijklmnop"))
        XCTAssertTrue(workspaceOperationIDIsValid(String(repeating: "a", count: 128)))
        XCTAssertFalse(workspaceOperationIDIsValid("short"))
        XCTAssertFalse(workspaceOperationIDIsValid(String(repeating: "a", count: 129)))
        XCTAssertFalse(workspaceOperationIDIsValid("has space in it"))
        XCTAssertFalse(workspaceOperationIDIsValid("slashes/are/no"))
        XCTAssertFalse(workspaceOperationIDIsValid(""))
    }

    func testOperationDigestIsStableAcrossKeyOrder() {
        let left: [String: Value] = ["b": .int(2), "a": .string("x")]
        let right: [String: Value] = ["a": .string("x"), "b": .int(2)]
        XCTAssertEqual(
            workspaceOperationDigest(tool: "notes_pin", arguments: left),
            workspaceOperationDigest(tool: "notes_pin", arguments: right)
        )
        XCTAssertNotEqual(
            workspaceOperationDigest(tool: "notes_pin", arguments: left),
            workspaceOperationDigest(tool: "notes_unpin", arguments: left)
        )
        XCTAssertEqual(workspaceOperationDigest(tool: "notes_pin", arguments: left).count, 64)
    }

    // MARK: - Dispatcher

    private final class FakeNativeTools: @unchecked Sendable {
        var received: [String: [[String: Value]]] = [:]
        var error: (any Error)?
        var blockFirstCall = false
        /// The checklist item texts a `notes_checklist` get returns.
        var checklistItemTexts: [String] = []
        /// The items a batch dry run returns, when set.
        var batchDryItems: [[String: Value]]?

        func tool(named name: String) -> Tool {
            Tool(
                name: name,
                description: "fake",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(title: name, readOnlyHint: false, openWorldHint: false)
            ) { arguments in
                self.received[name, default: []].append(arguments)
                if name == "notes_checklist", arguments["action"]?.stringValue == "get" {
                    let items: [Value] = self.checklistItemTexts.enumerated().map { index, text in
                        .object([
                            "index": .int(index), "text": .string(text), "done": .bool(false),
                        ])
                    }
                    return Value.object(["items": .array(items), "total": .int(items.count)])
                }
                if let error = self.error { throw error }
                if arguments["dryRun"]?.boolValue == true, let items = self.batchDryItems,
                    name == "notes_batch_delete" || name == "notes_batch_move"
                {
                    return Value.object([
                        "dryRun": .bool(true),
                        "items": .array(items.map { Value.object($0) }),
                    ])
                }
                var result: [String: Value] = ["native": .string(name)]
                if arguments["dryRun"]?.boolValue == true {
                    result["revisionBefore"] = .string("fake-revision")
                }
                return .object(result)
            }
        }

        func dispatcher(store: NotesWorkspaceJournalStore) -> NotesWorkspaceMutateDispatcher {
            let names = [
                "notes_pin", "notes_delete", "notes_add_attachment", "notes_edit", "notes_move",
                "notes_checklist", "notes_native_tags", "notes_table", "notes_link",
                "notes_batch_delete", "notes_batch_move",
            ]
            return NotesWorkspaceMutateDispatcher(
                toolsProvider: { names.map { self.tool(named: $0) } },
                journal: store
            )
        }

        func calls(to name: String) -> Int { received[name]?.count ?? 0 }

        func checklistReads() -> Int {
            received["notes_checklist"]?.filter { $0["action"]?.stringValue == "get" }.count ?? 0
        }
    }

    private let pinArguments: [String: Value] = [
        "note_uuid": .string("NOTE-UUID"),
        "folder_identifier": .string("FOLDER-UUID"),
    ]

    func testDispatcherRunsOnceAndReplays() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let first = try await dispatcher.run(
            operationID: "operation-pin1",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertFalse(first.isError)
        XCTAssertEqual(first.value.objectValue?["native"]?.stringValue, "notes_pin")
        // The native tool saw the adapted arguments.
        XCTAssertEqual(fake.received["notes_pin"]?.first?["id"]?.stringValue, "NOTE-UUID")
        XCTAssertEqual(fake.received["notes_pin"]?.first?["pinned"]?.boolValue, true)
        XCTAssertEqual(fake.received["notes_pin"]?.first?["folderIdentifier"]?.stringValue, "FOLDER-UUID")

        let second = try await dispatcher.run(
            operationID: "operation-pin1",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertEqual(second.value, first.value)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
    }

    func testDispatcherCanonicalizesToolSpellings() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        _ = try await dispatcher.run(operationID: "operation-pin2", tool: "notesctl_pin", arguments: pinArguments)
        // The same change under iMCP's spelling replays, it does not rerun
        // or conflict.
        let replay = try await dispatcher.run(
            operationID: "operation-pin2",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertFalse(replay.isError)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
    }

    func testDispatcherRefusesADifferentChangeUnderOneID() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        _ = try await dispatcher.run(
            operationID: "operation-pin3",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        var other = pinArguments
        other["note_uuid"] = .string("OTHER-NOTE")
        let refused = try await dispatcher.run(
            operationID: "operation-pin3",
            tool: "notes_pin_by_uuid",
            arguments: other
        )
        XCTAssertTrue(refused.isError)
        XCTAssertEqual(refused.value.objectValue?["code"]?.stringValue, "operation_conflict")
        XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
    }

    func testDispatcherReportsStartedWithoutResultAsInProgress() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let digest = workspaceOperationDigest(tool: "notes_pin_by_uuid", arguments: pinArguments)
        _ = try store.begin(operationID: "operation-pin4", digest: digest, tool: "notes_pin_by_uuid", started: 1)
        let dispatcher = fake.dispatcher(store: store)
        let result = try await dispatcher.run(
            operationID: "operation-pin4",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.value.objectValue?["code"]?.stringValue, "operation_in_progress")
        XCTAssertEqual(fake.calls(to: "notes_pin"), 0)
    }

    func testDispatcherRefusesBadIDsAndToolsWithoutJournaling() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let shortID = try await dispatcher.run(
            operationID: "short",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertEqual(shortID.value.objectValue?["code"]?.stringValue, "invalid_operation_id")
        let unknown = try await dispatcher.run(
            operationID: "operation-pin5",
            tool: "notes_delete",
            arguments: pinArguments
        )
        XCTAssertEqual(unknown.value.objectValue?["code"]?.stringValue, "tool_not_allowed")
        // A guarded change missing its folder guard is refused up front.
        let unguarded = try await dispatcher.run(
            operationID: "operation-pin6",
            tool: "notes_pin_by_uuid",
            arguments: ["note_uuid": .string("NOTE-UUID")]
        )
        XCTAssertEqual(unguarded.value.objectValue?["code"]?.stringValue, "invalid_argument")
        XCTAssertTrue(store.entries().isEmpty)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 0)
        XCTAssertEqual(fake.calls(to: "notes_delete"), 0)
    }

    func testDispatcherRefusesMacPathForAttachAndFreesTheID() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let staged: [String: Value] = [
            "note_uuid": .string("NOTE-UUID"),
            "folder_identifier": .string("FOLDER-UUID"),
            "mac_path": .string("/Users/someone/Desktop/file.pdf"),
        ]
        let refused = try await dispatcher.run(
            operationID: "operation-att1",
            tool: "notes_attach_file",
            arguments: staged
        )
        XCTAssertEqual(refused.value.objectValue?["code"]?.stringValue, "mac_path_refused")
        XCTAssertTrue(store.entries().isEmpty)

        var uploaded = staged
        uploaded.removeValue(forKey: "mac_path")
        uploaded["data_base64"] = .string("aGVsbG8=")
        uploaded["filename"] = .string("hello.txt")
        let attached = try await dispatcher.run(
            operationID: "operation-att1",
            tool: "notes_attach_file",
            arguments: uploaded
        )
        XCTAssertFalse(attached.isError)
        XCTAssertEqual(fake.received["notes_add_attachment"]?.first?["filename"]?.stringValue, "hello.txt")
    }

    func testDispatcherJournalsNativeErrorsAndReplaysThem() async throws {
        let fake = FakeNativeTools()
        fake.error = NotesWriteError.invalid("The note changed since it was read")
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let first = try await dispatcher.run(
            operationID: "operation-err1",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertTrue(first.isError)
        XCTAssertEqual(first.value.objectValue?["code"]?.stringValue, "invalid_argument")
        let second = try await dispatcher.run(
            operationID: "operation-err1",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertEqual(second.value, first.value)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
    }

    func testDispatcherRefusesAChangeWhoseInnerToolThisClientIsNotOffered() async throws {
        // notes_pin is switched off, so it is not among the tools offered to this client.
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let offered: Set<String> = ["notes_delete", "notes_edit", "notes_checklist"]
        let first = try await ToolCallContext.$offeredToolNames.withValue(offered) {
            try await dispatcher.run(
                operationID: "operation-gate1",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
        }
        XCTAssertTrue(first.isError)
        XCTAssertEqual(first.value.objectValue?["status"]?.stringValue, "error")
        XCTAssertEqual(first.value.objectValue?["code"]?.stringValue, "tool_not_available")
        XCTAssertTrue(
            first.value.objectValue?["message"]?.stringValue?.contains("notes_pin") == true,
            "\(first.value)"
        )
        XCTAssertEqual(fake.calls(to: "notes_pin"), 0)
        // The refusal is the operation's recorded result in the journal.
        let entries = store.entries()
        XCTAssertEqual(entries.map(\.operationID), ["operation-gate1"])
        XCTAssertEqual(entries.first?.result, first.value)
        XCTAssertEqual(entries.first?.isError, true)
        // A replay returns the recorded refusal without running the change, even when the
        // inner tool is offered again by then.
        let replay = try await ToolCallContext.$offeredToolNames.withValue(offered.union(["notes_pin"])) {
            try await dispatcher.run(
                operationID: "operation-gate1",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
        }
        XCTAssertTrue(replay.isError)
        XCTAssertEqual(replay.value, first.value)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 0)
    }

    func testDispatcherRunsWhenTheInnerToolIsOffered() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let result = try await ToolCallContext.$offeredToolNames.withValue(["notes_pin"]) {
            try await dispatcher.run(
                operationID: "operation-gate2",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
        }
        XCTAssertFalse(result.isError)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
    }

    func testWorkspacePreviewClassification() {
        for tool in [
            "notes_preview_edit", "notesctl_preview_trash", "notes_preview_change",
            "notes_preview_batch", "notes_preview_attach_file", "notes_preview_add_content",
            "notes_preview_drawing", "notes_preview_delete_table_row", "notes_preview_prune_table",
        ] {
            XCTAssertTrue(workspaceMutateIsPreviewChange(tool, arguments: [:]), tool)
        }
        for tool in ["notes_apply_edit", "notes_trash", "notes_create_from_blocks", "notes_pin_by_uuid"] {
            XCTAssertFalse(workspaceMutateIsPreviewChange(tool, arguments: [:]), tool)
        }
        XCTAssertTrue(
            workspaceMutateIsPreviewChange(
                "notes_move_reviewed",
                arguments: ["dry_run": .bool(true)]
            )
        )
        XCTAssertFalse(
            workspaceMutateIsPreviewChange(
                "notes_move_reviewed",
                arguments: ["dryRun": .bool(false)]
            )
        )
        XCTAssertFalse(workspaceMutateIsPreviewChange("notes_move_reviewed", arguments: [:]))
    }

    func testWorkspaceCallIsWriteReadsTheArguments() {
        func tool(_ name: String, readOnly: Bool = false) -> Tool {
            Tool(
                name: name,
                description: "fake",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(title: name, readOnlyHint: readOnly, openWorldHint: false)
            ) { _ in Value.object([:]) }
        }
        // A dry run of a private tool is a read, as NotesPrivate.isWrite counts it.
        XCTAssertFalse(workspaceCallIsWrite(tool("notes_edit"), arguments: ["dryRun": .bool(true)]))
        XCTAssertTrue(workspaceCallIsWrite(tool("notes_edit"), arguments: [:]))
        XCTAssertTrue(workspaceCallIsWrite(tool("notes_edit"), arguments: ["dryRun": .bool(false)]))
        XCTAssertFalse(
            workspaceCallIsWrite(tool("notes_checklist"), arguments: ["action": .string("get")])
        )
        XCTAssertTrue(
            workspaceCallIsWrite(tool("notes_checklist"), arguments: ["action": .string("set")])
        )
        // A preview workspace change is a read; an apply is a change.
        let mutate = tool(NotesWorkspaceMutateTools.toolName)
        XCTAssertFalse(
            workspaceCallIsWrite(
                mutate,
                arguments: [
                    "tool": .string("notes_preview_edit"),
                    "arguments": .object(["note_uuid": .string("N")]),
                ]
            )
        )
        XCTAssertTrue(
            workspaceCallIsWrite(
                mutate,
                arguments: [
                    "tool": .string("notes_apply_edit"),
                    "arguments": .object(["note_uuid": .string("N")]),
                ]
            )
        )
        XCTAssertFalse(
            workspaceCallIsWrite(
                mutate,
                arguments: [
                    "tool": .string("notes_move_reviewed"),
                    "arguments": .object(["dryRun": .bool(true)]),
                ]
            )
        )
        // A tool that only reads stays a read whatever its arguments say.
        XCTAssertFalse(
            workspaceCallIsWrite(tool("notes_get", readOnly: true), arguments: ["id": .string("N")])
        )
    }

    func testDispatcherFreesTheIDWhenCancelled() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        // Cancelled before the native tool runs: ID is freed so a retry succeeds.
        let cancelledTask = Task {
            try await withTaskCancellationHandler {
                try await dispatcher.run(
                    operationID: "operation-can1",
                    tool: "notes_pin_by_uuid",
                    arguments: pinArguments
                )
            } onCancel: {
            }
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
        } catch is CancellationError {
            // expected
        }
        if fake.calls(to: "notes_pin") == 0 {
            XCTAssertTrue(store.entries().isEmpty)
            let retried = try await dispatcher.run(
                operationID: "operation-can1",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
            XCTAssertFalse(retried.isError)
            XCTAssertEqual(fake.calls(to: "notes_pin"), 1)
        }

        // Cancelled after the native tool was invoked: keeps the in-progress record
        // so retrying the same operationID cannot double-mutate.
        fake.error = CancellationError()
        do {
            _ = try await dispatcher.run(
                operationID: "operation-can2",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
            XCTFail("a cancelled change must throw")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(store.entries().count(where: { $0.operationID == "operation-can2" }), 1)
        fake.error = nil
        let replay = try await dispatcher.run(
            operationID: "operation-can2",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertTrue(replay.isError)
    }

    func testDispatcherExecutesDrawingPreviewAndPruneApply() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)

        let preview = try await dispatcher.run(
            operationID: "operation-draw1",
            tool: "notes_preview_drawing",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "svg": .string("<svg/>"),
            ]
        )
        XCTAssertFalse(preview.isError)
        // The preview reached notes_edit as a dry run and minted its token.
        XCTAssertEqual(fake.received["notes_edit"]?.first?["dryRun"]?.boolValue, true)
        XCTAssertEqual(preview.value.objectValue?["revisionBefore"]?.stringValue, "fake-revision")

        let prune = try await dispatcher.run(
            operationID: "operation-prune1",
            tool: "notesctl_apply_prune_table",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "orphan_attachment": .string("ORPHAN"),
                "visible_table": .string("VISIBLE"),
                "revision_before": .string("prune-token"),
            ]
        )
        XCTAssertFalse(prune.isError)
        let pruneEdit = fake.received["notes_edit"]?.last?["edits"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(pruneEdit?["op"]?.stringValue, "prune_table")
        XCTAssertEqual(
            fake.received["notes_edit"]?.last?["revisionBefore"]?.stringValue,
            "prune-token"
        )
    }

    func testDispatcherExecutesChangeKindsOnce() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)

        let previewArguments: [String: Value] = [
            "note_uuid": .string("NOTE-UUID"),
            "folder_identifier": .string("FOLDER-UUID"),
            "kind": .string("add_table"),
            "change": .object(["rows": .array([.array([.string("a")])])]),
        ]
        let first = try await dispatcher.run(
            operationID: "operation-kind1",
            tool: "notes_preview_change",
            arguments: previewArguments
        )
        XCTAssertFalse(first.isError)
        XCTAssertEqual(fake.received["notes_table"]?.first?["action"]?.stringValue, "create")
        XCTAssertEqual(fake.received["notes_table"]?.first?["dryRun"]?.boolValue, true)
        XCTAssertEqual(first.value.objectValue?["revisionBefore"]?.stringValue, "fake-revision")

        // A replay returns the recorded preview without running again.
        let replay = try await dispatcher.run(
            operationID: "operation-kind1",
            tool: "notes_preview_change",
            arguments: previewArguments
        )
        XCTAssertEqual(replay.value, first.value)
        XCTAssertEqual(fake.calls(to: "notes_table"), 1)

        // The same ID with a different change conflicts, across kinds.
        var other = previewArguments
        other["change"] = .object(["rows": .array([.array([.string("b")])])])
        let conflict = try await dispatcher.run(
            operationID: "operation-kind1",
            tool: "notes_preview_change",
            arguments: other
        )
        XCTAssertTrue(conflict.isError)
        XCTAssertEqual(conflict.value.objectValue?["code"]?.stringValue, "operation_conflict")
        XCTAssertEqual(fake.calls(to: "notes_table"), 1)

        // An apply-kind executes its native tool with the preview's token.
        let pin = try await dispatcher.run(
            operationID: "operation-kind2",
            tool: "notes_apply_change",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("pin"),
                "change": .object([:]),
                "revision_before": .string("pin-token"),
            ]
        )
        XCTAssertFalse(pin.isError)
        XCTAssertEqual(fake.received["notes_pin"]?.first?["pinned"]?.boolValue, true)
        XCTAssertEqual(fake.received["notes_pin"]?.first?["revisionBefore"]?.stringValue, "pin-token")
    }

    func testDispatcherReportsInProgressForANewKind() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let arguments: [String: Value] = [
            "note_uuid": .string("NOTE-UUID"),
            "folder_identifier": .string("FOLDER-UUID"),
            "svg": .string("<svg/>"),
            "svg_analysis_digest": .string("d1"),
            "revision_before": .string("tok"),
        ]
        _ = try store.begin(
            operationID: "operation-draw2",
            digest: workspaceOperationDigest(tool: "notes_apply_drawing", arguments: arguments),
            tool: "notes_apply_drawing",
            started: 1
        )
        let dispatcher = fake.dispatcher(store: store)
        let result = try await dispatcher.run(
            operationID: "operation-draw2",
            tool: "notes_apply_drawing",
            arguments: arguments
        )
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.value.objectValue?["code"]?.stringValue, "operation_in_progress")
        XCTAssertEqual(fake.calls(to: "notes_edit"), 0)
    }

    func testDispatcherResolvesCheckMatchToAnIndex() async throws {
        let fake = FakeNativeTools()
        fake.checklistItemTexts = ["Buy milk", "Ship the release today", "Done thing"]
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)

        let result = try await dispatcher.run(
            operationID: "operation-match1",
            tool: "notes_check",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "match": .string("ship"),
            ]
        )
        XCTAssertFalse(result.isError)
        XCTAssertEqual(fake.checklistReads(), 1)
        let set = fake.received["notes_checklist"]?.last
        XCTAssertEqual(set?["action"]?.stringValue, "set")
        XCTAssertEqual(set?["index"]?.intValue, 1)
        XCTAssertNil(set?["text"])
        XCTAssertEqual(set?["done"]?.boolValue, true)

        // The apply kind resolves the same way, with its token forwarded.
        let apply = try await dispatcher.run(
            operationID: "operation-match2",
            tool: "notes_apply_change",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("uncheck"),
                "change": .object(["match": .string("milk")]),
                "revision_before": .string("tok"),
            ]
        )
        XCTAssertFalse(apply.isError)
        XCTAssertEqual(fake.received["notes_checklist"]?.last?["index"]?.intValue, 0)
        XCTAssertEqual(fake.received["notes_checklist"]?.last?["done"]?.boolValue, false)
        XCTAssertEqual(fake.received["notes_checklist"]?.last?["revisionBefore"]?.stringValue, "tok")
    }

    func testDispatcherCheckMatchAmbiguousAndMissingAreJournaled() async throws {
        let fake = FakeNativeTools()
        fake.checklistItemTexts = ["apple pie", "apple tart"]
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)

        let arguments: [String: Value] = [
            "note_uuid": .string("NOTE-UUID"),
            "folder_identifier": .string("FOLDER-UUID"),
            "kind": .string("check"),
            "change": .object(["match": .string("apple")]),
        ]
        let first = try await dispatcher.run(
            operationID: "operation-match3",
            tool: "notes_preview_change",
            arguments: arguments
        )
        XCTAssertTrue(first.isError)
        XCTAssertEqual(first.value.objectValue?["code"]?.stringValue, "ambiguous_paragraph")
        // The set itself never ran, and a retry replays the recorded refusal
        // without reading the checklist again.
        XCTAssertEqual(fake.received["notes_checklist"]?.filter { $0["action"]?.stringValue == "set" }.count, 0)
        let replay = try await dispatcher.run(
            operationID: "operation-match3",
            tool: "notes_preview_change",
            arguments: arguments
        )
        XCTAssertEqual(replay.value, first.value)
        XCTAssertEqual(fake.checklistReads(), 1)

        let missing = try await dispatcher.run(
            operationID: "operation-match4",
            tool: "notes_preview_change",
            arguments: [
                "note_uuid": .string("NOTE-UUID"), "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("check"),
                "change": .object(["match": .string("zzz")]),
            ]
        )
        XCTAssertEqual(missing.value.objectValue?["code"]?.stringValue, "invalid_request")
        XCTAssertEqual(missing.value.objectValue?["message"]?.stringValue, "Checklist item not found")
    }

    func testDispatcherCheckByIndexBoundsAreCheckedBeforeWriting() async throws {
        let fake = FakeNativeTools()
        fake.checklistItemTexts = ["one", "two"]
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)

        // An out-of-range index refuses in the preview (and the apply alike)
        // without the set reaching the native tool.
        let outOfRange = try await dispatcher.run(
            operationID: "operation-index1",
            tool: "notes_preview_change",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("check"),
                "change": .object(["index": .int(5)]),
            ]
        )
        XCTAssertTrue(outOfRange.isError)
        XCTAssertEqual(outOfRange.value.objectValue?["code"]?.stringValue, "invalid_index")
        XCTAssertEqual(
            outOfRange.value.objectValue?["message"]?.stringValue,
            "The note has 2 checklist items; index is zero based."
        )
        XCTAssertEqual(fake.received["notes_checklist"]?.filter { $0["action"]?.stringValue == "set" }.count, 0)

        // The direct check tool's index form is bounds-checked the same way.
        let direct = try await dispatcher.run(
            operationID: "operation-index2",
            tool: "notes_uncheck",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "index": .int(2),
            ]
        )
        XCTAssertTrue(direct.isError)
        XCTAssertEqual(direct.value.objectValue?["code"]?.stringValue, "invalid_index")

        // An in-range index runs the set with that index.
        let inRange = try await dispatcher.run(
            operationID: "operation-index3",
            tool: "notes_preview_change",
            arguments: [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("uncheck"),
                "change": .object(["index": .int(1)]),
            ]
        )
        XCTAssertFalse(inRange.isError)
        XCTAssertEqual(fake.received["notes_checklist"]?.last?["index"]?.intValue, 1)
        XCTAssertEqual(fake.received["notes_checklist"]?.last?["dryRun"]?.boolValue, true)
    }

    func testAddTablePlanRefusesBadRowShapesBeforeJournaling() async throws {
        func changeArguments(rows: [Value]) -> [String: Value] {
            [
                "note_uuid": .string("NOTE-UUID"),
                "folder_identifier": .string("FOLDER-UUID"),
                "kind": .string("add_table"),
                "change": .object(["rows": .array(rows)]),
            ]
        }
        func cell(_ text: String) -> Value { .string(text) }
        let badShapes: [[Value]] = [
            // Ragged rows.
            [.array([cell("a")]), .array([cell("b"), cell("c")])],
            // Over the 1000-row limit.
            Array(repeating: .array([cell("x")]), count: 1001),
            // Over the 100-column limit.
            [.array(Array(repeating: cell("x"), count: 101))],
            // A tab inside a cell.
            [.array([cell("a\tb")])],
        ]
        for rows in badShapes {
            XCTAssertThrowsError(try plan("notes_preview_change", changeArguments(rows: rows))) { error in
                XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
            }
        }

        // Through the dispatcher the refusal happens before journaling: no
        // entry is recorded and the native table tool never runs.
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        let refused = try await dispatcher.run(
            operationID: "operation-table1",
            tool: "notes_preview_change",
            arguments: changeArguments(rows: badShapes[0])
        )
        XCTAssertTrue(refused.isError)
        XCTAssertEqual(refused.value.objectValue?["code"]?.stringValue, "invalid_argument")
        XCTAssertTrue(store.entries().isEmpty)
        XCTAssertEqual(fake.calls(to: "notes_table"), 0)

        // A well-shaped table still plans.
        let planned = try plan("notes_preview_change", changeArguments(rows: [.array([cell("a"), cell("b")])]))
        XCTAssertEqual(planned.tool, "notes_table")
        XCTAssertEqual(planned.arguments["dryRun"]?.boolValue, true)
    }

    func testDispatcherBatchPreviewValidatesSuppliedFoldersPerItem() async throws {
        let fake = FakeNativeTools()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        // UUID-shaped folders in a comparable form prove the mismatch.
        let uuidArguments: [String: Value] = [
            "operation": .string("trash"),
            "notes": .array([
                .object([
                    "identifier": .string("11111111-1111-1111-1111-111111111111"),
                    "folderIdentifier": .string("AAAAAAAA-1111-1111-1111-111111111111"),
                ]),
                .object([
                    "identifier": .string("22222222-2222-2222-2222-222222222222"),
                    "folderIdentifier": .string("BBBBBBBB-2222-2222-2222-222222222222"),
                ]),
            ]),
        ]
        fake.batchDryItems = [
            [
                "identifier": .string("11111111-1111-1111-1111-111111111111"),
                "folderIdentifier": .string("aaaaaaaa-1111-1111-1111-111111111111"),
                "ifFolderIdentifier": .string("aaaaaaaa-1111-1111-1111-111111111111"),
                "ifRevision": .string("tok1"),
            ],
            [
                "identifier": .string("22222222-2222-2222-2222-222222222222"),
                "folderIdentifier": .string("CCCCCCCC-3333-3333-3333-333333333333"),
                "ifFolderIdentifier": .string("CCCCCCCC-3333-3333-3333-333333333333"),
                "ifRevision": .string("tok2"),
            ],
        ]
        let result = try await dispatcher.run(
            operationID: "operation-batch1",
            tool: "notes_preview_batch",
            arguments: uuidArguments
        )
        XCTAssertFalse(result.isError)
        let items = result.value.objectValue?["items"]?.arrayValue
        XCTAssertEqual(items?.count, 2)
        // The matching note keeps its reviewed item, case-insensitively.
        XCTAssertEqual(items?.first?.objectValue?["ifRevision"]?.stringValue, "tok1")
        // The mismatched note is a per-item error with no token to apply.
        let failed = items?.last?.objectValue
        XCTAssertEqual(failed?["id"]?.stringValue, "22222222-2222-2222-2222-222222222222")
        XCTAssertEqual(
            failed?["error"]?.stringValue,
            "the note is not in folder BBBBBBBB-2222-2222-2222-222222222222 anymore"
        )
        XCTAssertNil(failed?["ifRevision"])

        // A replay returns the validated items without another dry run.
        let replay = try await dispatcher.run(
            operationID: "operation-batch1",
            tool: "notes_preview_batch",
            arguments: uuidArguments
        )
        XCTAssertEqual(replay.value, result.value)
        XCTAssertEqual(fake.calls(to: "notes_batch_delete"), 1)
    }

    func testJournalAbandonWithWrongDigestKeepsTheEntry() throws {
        let store = NotesWorkspaceJournalStore(file: journalFile())
        _ = try store.begin(operationID: "operation-0003", digest: "aaa", tool: "notes_pin", started: 1)
        try store.abandon(operationID: "operation-0003", digest: "zzz")
        XCTAssertEqual(store.entries().map(\.operationID), ["operation-0003"])
        XCTAssertEqual(
            try store.begin(operationID: "operation-0003", digest: "aaa", tool: "notes_pin", started: 2),
            .inProgress
        )
    }

    // MARK: - Dispatch plans

    private func plan(_ tool: String, _ arguments: [String: Value]) throws -> WorkspaceMutatePlan {
        try workspaceMutatePlan(tool: tool, arguments: arguments)
    }

    func testPlansAdaptEngineShapesToNativeOnes() throws {
        let move = try plan(
            "notes_move_reviewed",
            [
                "note_id": .string("N"), "folder": .string("Work"),
                "folder_identifier": .string("F"), "dry_run": .bool(true),
            ]
        )
        XCTAssertEqual(move.tool, "notes_move")
        XCTAssertEqual(move.arguments["id"]?.stringValue, "N")
        XCTAssertEqual(move.arguments["folderIdentifier"]?.stringValue, "F")
        XCTAssertEqual(move.arguments["dryRun"]?.boolValue, true)

        let create = try plan(
            "notes_create_from_blocks",
            [
                "title": .string("T"), "blocks": .array([]), "folder": .string("Work"),
            ]
        )
        XCTAssertEqual(create.tool, "notes_create_markdown")
        XCTAssertEqual(create.arguments["folder"]?.stringValue, "Work")

        let previewTrash = try plan("notes_preview_trash", pinArguments)
        XCTAssertEqual(previewTrash.tool, "notes_delete")
        XCTAssertEqual(previewTrash.arguments["dryRun"]?.boolValue, true)

        let tags = try plan(
            "notes_add_tags",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "tags": .array([.string("work")]),
            ]
        )
        XCTAssertEqual(tags.tool, "notes_native_tags")
        XCTAssertEqual(tags.arguments["action"]?.stringValue, "add")

        let checklist = try plan(
            "notes_checklist_add",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "items": .array([.string("milk")]), "checked": .bool(true),
            ]
        )
        XCTAssertEqual(checklist.tool, "notes_checklist")
        XCTAssertEqual(checklist.arguments["done"]?.boolValue, true)

        let check = try plan(
            "notes_check",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"), "index": .int(2),
            ]
        )
        XCTAssertEqual(check.arguments["index"]?.intValue, 2)
        XCTAssertEqual(check.arguments["done"]?.boolValue, true)
    }

    func testPlansRefuseConflictingOrWrongTypedAliases() {
        // A wrong-typed dry_run used to read as absent and plan a real move
        // for a caller that meant to preview; conflicting spellings refuse.
        for arguments: [String: Value] in [
            ["note_id": .string("N"), "folder": .string("Work"), "dry_run": .string("true")],
            ["note_id": .string("N"), "folder": .string("Work"), "dry_run": .bool(true), "dryRun": .bool(false)],
            ["note_id": .string("N"), "note_uuid": .string("OTHER"), "folder": .string("Work")],
            ["note_id": .int(7), "folder": .string("Work")],
        ] {
            XCTAssertThrowsError(try plan("notes_move_reviewed", arguments)) { error in
                XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
            }
        }
        // Agreeing repeats plan once, on the camelCase the native tool takes.
        XCTAssertNoThrow(
            try plan(
                "notes_move_reviewed",
                [
                    "note_id": .string("N"), "note_uuid": .string("N"), "folder": .string("Work"),
                    "dry_run": .bool(true), "dryRun": .bool(true),
                ]
            )
        )
    }

    func testPlansForBatchAndEditPairs() throws {
        let previewBatch = try plan(
            "notes_preview_batch",
            [
                "operation": .string("move"), "folder": .string("Work"),
                "notes": .array([
                    .object(["identifier": .string("N1"), "folderIdentifier": .string("F1")]),
                    .object(["identifier": .string("N2"), "folderIdentifier": .string("F2")]),
                ]),
            ]
        )
        XCTAssertEqual(previewBatch.tool, "notes_batch_move")
        XCTAssertEqual(previewBatch.arguments["ids"]?.arrayValue?.compactMap(\.stringValue), ["N1", "N2"])
        XCTAssertEqual(previewBatch.arguments["dryRun"]?.boolValue, true)

        let applyBatch = try plan(
            "notes_apply_batch",
            [
                "operation": .string("trash"),
                "items": .array([
                    .object([
                        "identifier": .string("N1"), "ifRevision": .string("r"),
                        "ifFolderIdentifier": .string("F1"),
                    ])
                ]),
            ]
        )
        XCTAssertEqual(applyBatch.tool, "notes_batch_delete")
        XCTAssertEqual(applyBatch.arguments["items"]?.arrayValue?.count, 1)

        let row = try plan(
            "notes_preview_delete_table_row",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "table_attachment": .string("T1"), "key": .string("ISBN"), "value": .string("123"),
            ]
        )
        XCTAssertEqual(row.tool, "notes_edit")
        XCTAssertEqual(row.arguments["dryRun"]?.boolValue, true)
        let edit = row.arguments["edits"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(edit?["op"]?.stringValue, "delete_row")
        XCTAssertEqual(edit?["attachment"]?.stringValue, "T1")
        XCTAssertEqual(edit?["key"]?.stringValue, "ISBN")
    }

    func testChangeKindsWithoutNativeEquivalentAreRefused() {
        // A highlight without a match has nothing for notes_edit to name (the
        // engine highlights the whole note; notes_edit formats one stretch).
        XCTAssertThrowsError(
            try plan(
                "notes_preview_change",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "kind": .string("highlight"),
                    "change": .object(["color": .string("Pink")]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "unsupported_change")
        }
        // An add_table without rows asks for the engine's empty table, which
        // the native table create cannot express (it builds from row text).
        XCTAssertThrowsError(
            try plan(
                "notes_preview_change",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "kind": .string("add_table"),
                    "change": .object([:]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "unsupported_change")
        }
        // An unknown kind is the engine builder's whole-call refusal.
        XCTAssertThrowsError(
            try plan(
                "notes_preview_change",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "kind": .string("bogus"),
                    "change": .object([:]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
        // The edit kind still plans onto notes_edit.
        XCTAssertEqual(
            ((try? plan(
                "notes_preview_change",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "kind": .string("edit"),
                    "change": .object(["operations": .array([.object(["op": .string("replace")])])]),
                ]
            ))?.tool),
            "notes_edit"
        )
    }

    func testPlansForDrawingPair() throws {
        let preview = try plan(
            "notes_preview_drawing",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "svg": .string("<svg/>"), "allow_svg_loss": .array([.string("drop-content")]),
                "svg_analysis_digest": .string("d1"),
            ]
        )
        XCTAssertEqual(preview.tool, "notes_edit")
        XCTAssertEqual(preview.arguments["dryRun"]?.boolValue, true)
        XCTAssertNil(preview.arguments["revisionBefore"])
        let edit = preview.arguments["edits"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(edit?["op"]?.stringValue, "insert_drawing")
        XCTAssertEqual(edit?["svg"]?.stringValue, "<svg/>")
        XCTAssertEqual(edit?["svg_analysis_digest"]?.stringValue, "d1")

        let apply = try plan(
            "notes_apply_drawing",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "drawing": .object(["strokes": .array([])]),
                "revision_before": .string("tok"),
            ]
        )
        XCTAssertEqual(apply.arguments["revisionBefore"]?.stringValue, "tok")
        XCTAssertNil(apply.arguments["dryRun"])

        // Exactly one of svg and drawing, as the engine's builder requires.
        for arguments in [
            ["note_uuid": .string("N"), "folder_identifier": .string("F")] as [String: Value],
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "svg": .string("<svg/>"),
                "drawing": .object(["strokes": .array([])]),
            ],
        ] {
            XCTAssertThrowsError(try plan("notes_preview_drawing", arguments)) { error in
                XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
            }
        }
        // Loss keys go with svg only, and an SVG apply needs the digest.
        XCTAssertThrowsError(
            try plan(
                "notes_preview_drawing",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "drawing": .object(["strokes": .array([])]),
                    "allow_svg_loss": .array([]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
        XCTAssertThrowsError(
            try plan(
                "notes_apply_drawing",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "svg": .string("<svg/>"), "revision_before": .string("tok"),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
    }

    func testPlansForPrunePair() throws {
        let preview = try plan(
            "notes_preview_prune_table",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "orphan_attachment": .string("O"), "visible_table": .string("V"),
            ]
        )
        XCTAssertEqual(preview.tool, "notes_edit")
        XCTAssertEqual(preview.arguments["dryRun"]?.boolValue, true)
        let edit = preview.arguments["edits"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(edit?["op"]?.stringValue, "prune_table")
        XCTAssertEqual(edit?["orphan_attachment"]?.stringValue, "O")
        XCTAssertEqual(edit?["visible_table"]?.stringValue, "V")

        let apply = try plan(
            "notes_apply_prune_table",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "orphan_attachment": .string("O"), "visible_table": .string("V"),
                "revision_before": .string("tok"),
            ]
        )
        XCTAssertEqual(apply.arguments["revisionBefore"]?.stringValue, "tok")

        XCTAssertThrowsError(
            try plan(
                "notes_preview_prune_table",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "orphan_attachment": .string("o"), "visible_table": .string("O"),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
    }

    private func changeArguments(_ kind: String, _ change: [String: Value]) -> [String: Value] {
        [
            "note_uuid": .string("N"), "folder_identifier": .string("F"),
            "kind": .string(kind), "change": .object(change),
        ]
    }

    func testPlansForChangeKinds() throws {
        // add_table: scalar cells become their text, as the engine normalizes them.
        let table = try plan(
            "notes_preview_change",
            changeArguments(
                "add_table",
                [
                    "rows": .array([
                        .array([.string("a"), .int(2), .bool(true), .null])
                    ])
                ]
            )
        )
        XCTAssertEqual(table.tool, "notes_table")
        XCTAssertEqual(table.arguments["action"]?.stringValue, "create")
        XCTAssertEqual(table.arguments["dryRun"]?.boolValue, true)
        XCTAssertEqual(
            table.arguments["rows"]?.arrayValue?.first?.arrayValue?.compactMap(\.stringValue),
            ["a", "2", "True", ""]
        )

        // link modes map onto the matching notes_link actions.
        let rawLink = try plan(
            "notes_preview_change",
            changeArguments(
                "link",
                [
                    "mode": .string("url"), "url": .string("https://example.com"),
                    "after_match": .string("Intro"),
                ]
            )
        )
        XCTAssertEqual(rawLink.tool, "notes_link")
        XCTAssertEqual(rawLink.arguments["action"]?.stringValue, "insert_url")
        XCTAssertEqual(rawLink.arguments["card"]?.boolValue, false)
        XCTAssertEqual(rawLink.arguments["afterMatch"]?.stringValue, "Intro")

        let textLink = try plan(
            "notes_apply_change",
            [
                "note_uuid": .string("N"), "folder_identifier": .string("F"),
                "kind": .string("link"),
                "change": .object([
                    "mode": .string("text"), "url": .string("https://example.com"),
                    "text": .string("Example"),
                ]),
                "revision_before": .string("tok"),
            ]
        )
        XCTAssertEqual(textLink.arguments["label"]?.stringValue, "Example")
        XCTAssertEqual(textLink.arguments["revisionBefore"]?.stringValue, "tok")

        let noteLink = try plan(
            "notes_preview_change",
            changeArguments(
                "link",
                [
                    "mode": .string("note"), "target_note_uuid": .string("T"),
                ]
            )
        )
        XCTAssertEqual(noteLink.arguments["action"]?.stringValue, "insert")
        XCTAssertEqual(noteLink.arguments["target"]?.stringValue, "T")

        let card = try plan(
            "notes_preview_change",
            changeArguments("link_card", ["url": .string("https://example.com/page")])
        )
        XCTAssertEqual(card.tool, "notes_link")
        XCTAssertEqual(card.arguments["card"]?.boolValue, true)

        // section_link carries its keys onto insert_section.
        let section = try plan(
            "notes_preview_change",
            changeArguments(
                "section_link",
                [
                    "heading": .string("Gear"), "position": .string("below_title"),
                    "clear_existing_section_links": .bool(true),
                ]
            )
        )
        XCTAssertEqual(section.tool, "notes_link")
        XCTAssertEqual(section.arguments["action"]?.stringValue, "insert_section")
        XCTAssertEqual(section.arguments["heading"]?.stringValue, "Gear")
        XCTAssertEqual(section.arguments["position"]?.stringValue, "below_title")
        XCTAssertEqual(section.arguments["clearExistingSectionLinks"]?.boolValue, true)

        // checklist_add: checked starts the items done, replace replaces.
        let checklistAdd = try plan(
            "notes_preview_change",
            changeArguments(
                "checklist_add",
                [
                    "items": .array([.string("milk")]), "checked": .bool(true), "replace": .bool(true),
                ]
            )
        )
        XCTAssertEqual(checklistAdd.tool, "notes_checklist")
        XCTAssertEqual(checklistAdd.arguments["action"]?.stringValue, "add")
        XCTAssertEqual(checklistAdd.arguments["done"]?.boolValue, true)
        XCTAssertEqual(checklistAdd.arguments["replace"]?.boolValue, true)

        // check by match resolves through the plan's checklistMatch.
        let check = try plan(
            "notes_preview_change",
            changeArguments("check", ["match": .string("ship")])
        )
        XCTAssertEqual(check.tool, "notes_checklist")
        XCTAssertEqual(check.checklistMatch, "ship")
        XCTAssertEqual(check.arguments["done"]?.boolValue, true)

        let index = try plan(
            "notes_preview_change",
            changeArguments("uncheck", ["index": .int(3)])
        )
        XCTAssertNil(index.checklistMatch)
        XCTAssertEqual(index.arguments["index"]?.intValue, 3)

        // tags and pin.
        let tags = try plan(
            "notes_preview_change",
            changeArguments("add_tags", ["tags": .array([.string("work")])])
        )
        XCTAssertEqual(tags.tool, "notes_native_tags")
        XCTAssertEqual(tags.arguments["action"]?.stringValue, "add")

        let pin = try plan("notes_preview_change", changeArguments("pin", [:]))
        XCTAssertEqual(pin.tool, "notes_pin")
        XCTAssertEqual(pin.arguments["pinned"]?.boolValue, true)
    }

    func testChangeKindStructuralRefusals() {
        let cases: [[String: Value]] = [
            // An unknown key of the kind.
            changeArguments("pin", ["bogus": .bool(true)]),
            // A link mode without exactly its keys.
            changeArguments("link", ["mode": .string("text"), "url": .string("https://example.com")]),
            changeArguments("link", ["mode": .string("bogus")]),
            // A check takes exactly one of index and match.
            changeArguments("check", ["index": .int(1), "match": .string("x")]),
            changeArguments("check", [:]),
            changeArguments("check", ["index": .string("1")]),
            changeArguments("check", ["index": .int(-1)]),
            // A section link takes heading or paragraph_id, not both.
            changeArguments("section_link", ["heading": .string("H"), "paragraph_id": .string("P")]),
            changeArguments("section_link", ["position": .string("middle")]),
            changeArguments("section_link", ["target_folder_identifier": .string("TF")]),
            // A link card needs an http or https address.
            changeArguments("link_card", ["url": .string("ftp://example.com")]),
            // Table rows are lists of scalar cells.
            changeArguments("add_table", ["rows": .array([.string("notalist")])]),
            changeArguments("add_table", ["rows": .array([.array([.array([])])])]),
        ]
        for arguments in cases {
            XCTAssertThrowsError(try plan("notes_preview_change", arguments)) { error in
                XCTAssertEqual(
                    (error as? WorkspaceMutateError)?.code,
                    "invalid_argument",
                    "\(arguments["kind"]?.stringValue ?? "?")"
                )
            }
        }
        // A section link into another note (both UUIDs) needs its folder.
        let other = "11111111-1111-1111-1111-111111111111"
        let selfID = "22222222-2222-2222-2222-222222222222"
        XCTAssertThrowsError(
            try plan(
                "notes_preview_change",
                [
                    "note_uuid": .string(selfID), "folder_identifier": .string("F"),
                    "kind": .string("section_link"),
                    "change": .object(["target_note_uuid": .string(other)]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
    }

    func testChecklistMatchResolution() {
        // An exact (case-insensitive) item beats containing items.
        XCTAssertEqual(
            workspaceResolveChecklistMatch("milk", itemTexts: ["buy milk", "Milk", "milkshake"]),
            .found(1)
        )
        // Otherwise exactly one containing item wins.
        XCTAssertEqual(
            workspaceResolveChecklistMatch("ship", itemTexts: ["buy milk", "Ship the release", "done"]),
            .found(1)
        )
        // Several exact items are ambiguous, as are several containing ones.
        XCTAssertEqual(
            workspaceResolveChecklistMatch("milk", itemTexts: ["milk", "MILK"]),
            .failure(
                code: "ambiguous_paragraph",
                message: "match fits 2 checklist items; use a longer match or the item index"
            )
        )
        XCTAssertEqual(
            workspaceResolveChecklistMatch("apple", itemTexts: ["apple pie", "apple tart"]),
            .failure(
                code: "ambiguous_paragraph",
                message: "match fits 2 checklist items; use a longer match or the item index"
            )
        )
        // None, and a blank needle, are not found.
        XCTAssertEqual(
            workspaceResolveChecklistMatch("zzz", itemTexts: ["milk"]),
            .failure(code: "invalid_request", message: "Checklist item not found")
        )
        XCTAssertEqual(
            workspaceResolveChecklistMatch("  ", itemTexts: ["milk"]),
            .failure(code: "invalid_request", message: "Checklist item not found")
        )
        // Attachment glyphs are dropped and the ends trimmed, as the engine compares.
        XCTAssertEqual(
            workspaceResolveChecklistMatch("tag item", itemTexts: ["\u{FFFC}tag item "]),
            .found(0)
        )
    }

    func testBatchPreviewPlanCarriesFolderGuardsAndRefusesEmptyFolders() throws {
        let preview = try plan(
            "notes_preview_batch",
            [
                "operation": .string("trash"),
                "notes": .array([
                    .object(["identifier": .string("N1"), "folderIdentifier": .string("F1")])
                ]),
            ]
        )
        XCTAssertEqual(
            preview.batchFolderGuards,
            [WorkspaceBatchFolderGuard(identifier: "N1", folderIdentifier: "F1")]
        )
        XCTAssertThrowsError(
            try plan(
                "notes_preview_batch",
                [
                    "operation": .string("trash"),
                    "notes": .array([
                        .object(["identifier": .string("N1"), "folderIdentifier": .string("")])
                    ]),
                ]
            )
        ) { error in
            XCTAssertEqual((error as? WorkspaceMutateError)?.code, "invalid_argument")
        }
    }

    func testBatchPreviewFolderValidationForms() {
        let item: Value = .object([
            "identifier": .string("N1"),
            "folderIdentifier": .string("AAAAAAAA-1111-1111-1111-111111111111"),
            "folderScriptIdentifier": .string("x-coredata://STORE/ICFolder/p7"),
            "ifFolderIdentifier": .string("AAAAAAAA-1111-1111-1111-111111111111"),
            "ifRevision": .string("tok"),
        ])
        func validated(_ supplied: String, _ item: Value = item) -> Value {
            workspaceValidatedBatchPreview(
                .object(["dryRun": .bool(true), "items": .array([item])]),
                guards: [WorkspaceBatchFolderGuard(identifier: "N1", folderIdentifier: supplied)]
            )
        }
        // The stamped folder in either form (and UUID case) passes unchanged.
        XCTAssertEqual(
            validated("aaaaaaaa-1111-1111-1111-111111111111"),
            .object(["dryRun": .bool(true), "items": .array([item])])
        )
        XCTAssertEqual(
            validated("x-coredata://STORE/ICFolder/p7"),
            .object(["dryRun": .bool(true), "items": .array([item])])
        )
        // A different folder in a comparable form becomes a per-item error.
        let refused = validated("BBBBBBBB-2222-2222-2222-222222222222")
        XCTAssertEqual(
            refused.objectValue?["items"]?.arrayValue?.first?.objectValue?["error"]?.stringValue,
            "the note is not in folder BBBBBBBB-2222-2222-2222-222222222222 anymore"
        )
        XCTAssertNil(refused.objectValue?["items"]?.arrayValue?.first?.objectValue?["ifRevision"])
        // A UUID supplied against an item with no UUID stamp cannot be told
        // apart here, so it passes (the apply's own guard still holds).
        let scriptOnly: Value = .object([
            "identifier": .string("N1"),
            "folderScriptIdentifier": .string("x-coredata://STORE/ICFolder/p7"),
            "ifRevision": .string("tok"),
        ])
        XCTAssertEqual(
            validated("BBBBBBBB-2222-2222-2222-222222222222", scriptOnly),
            .object(["dryRun": .bool(true), "items": .array([scriptOnly])])
        )
    }

    // MARK: - Smart-folder translation

    private func translate(
        _ json: String,
        account: String? = "iCloud",
        accounts: [String] = ["iCloud", "On My Mac"],
        folderNamesByIdentifier: [String: String] = ["F1": "Work"],
        folderNames: [String] = ["Work", "Personal"],
        today: Date? = nil
    ) throws -> String {
        try workspaceSmartFolderBooleanQuery(
            queryText: json,
            accountName: account,
            accountNames: accounts,
            folderNamesByIdentifier: folderNamesByIdentifier,
            folderNames: folderNames,
            today: today ?? day(2026, 6, 15)
        )
    }

    func testSmartTranslationOfTheStoredTagShape() throws {
        // The shape macOS stores for a one-tag-rule smart folder (see
        // NotesInline): nested ands around a deleted clause and the tag.
        let stored =
            #"{"type":{"and":[{"deleted":false},{"and":[{"and":[{"deleted":false},{"and":[{"tag":"SMART"}]}]}]}]},"entity":"note"}"#
        XCTAssertEqual(try translate(stored), #"account:"iCloud" AND tag:"SMART""#)
        // And the translated text evaluates as the folder's notes do.
        let query = try parseBooleanNoteQuery(try translate(stored))
        var view = BooleanNoteView()
        view.account = "iCloud"
        view.tags = ["#smart"]
        XCTAssertTrue(query.evaluate(view: view))
        view.tags = []
        XCTAssertFalse(query.evaluate(view: view))
    }

    func testSmartTranslationOfGroupsFlagsAndFacets() throws {
        XCTAssertEqual(
            try translate(#"{"type":{"or":[{"pinned":true},{"passwordProtected":true}]}}"#),
            #"account:"iCloud" AND (pinned:true OR locked:true)"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"not":{"tag":"done"}}}"#),
            #"account:"iCloud" AND (NOT tag:"done")"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"shared":false}}"#),
            #"account:"iCloud" AND shared:false"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"checklistCompleted":true,"attachment":false}}"#),
            #"account:"iCloud" AND ((NOT has:attachment) AND checklist:done)"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"attachmentSection":1}}"#),
            #"account:"iCloud" AND (has:image OR has:video)"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"folder":"F1"}}"#),
            #"account:"iCloud" AND folder:"Work""#
        )
    }

    func testSmartTranslationRefusals() {
        for (json, why) in [
            (#"{"type":{"deleted":true}}"#, "matches deleted notes"),
            (#"{"type":{"or":[{"deleted":false},{"pinned":true}]}}"#, "unconditional"),
            (#"{"type":{"attachmentSection":6}}"#, "Document section"),
            (#"{"type":{"attachmentSection":9}}"#, "unknown section"),
            (#"{"type":{"mention":true}}"#, "mention"),
            (#"{"type":{"bogus":1}}"#, "unknown key"),
            (#"{"type":{"not":{"deleted":false}}}"#, "excludes every note"),
            ("not json", "unreadable"),
        ] {
            XCTAssertThrowsError(try translate(json), why) { error in
                XCTAssertEqual((error as? WorkspaceQueryError)?.code, "smart_folder_unsupported", why)
            }
        }
        // An account that can't be named exactly refuses the folder.
        XCTAssertThrowsError(
            try translate(#"{"type":{"pinned":true}}"#, account: "iCloud", accounts: ["iCloud", "icloud"])
        )
        XCTAssertThrowsError(try translate(#"{"type":{"pinned":true}}"#, account: nil))
        // A folder name two folders share refuses the folder filter.
        XCTAssertThrowsError(
            try translate(
                #"{"type":{"folder":"F1"}}"#,
                folderNamesByIdentifier: ["F1": "Work"],
                folderNames: ["Work", "Work"]
            )
        )
    }

    func testSmartTranslationOfRelativeAndAbsoluteDates() throws {
        XCTAssertEqual(
            try translate(#"{"type":{"creationDateRelativeRange":{"type":0}}}"#),
            #"account:"iCloud" AND created:2026-06-15"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"creationDateRelativeRange":{"type":2}}}"#),
            #"account:"iCloud" AND created:>=2026-06-08"#
        )
        XCTAssertEqual(
            try translate(#"{"type":{"modificationDateRelativeRange":{"type":4}}}"#),
            #"account:"iCloud" AND modified:>=2026-03-15"#
        )
        XCTAssertEqual(
            try translate(
                #"{"type":{"creationDateRelativeRange":{"type":6,"customAmount":2,"customUnit":2}}}"#
            ),
            #"account:"iCloud" AND created:>=2026-06-01"#
        )
        XCTAssertThrowsError(
            try translate(#"{"type":{"creationDateRelativeRange":{"type":6,"customAmount":3,"customUnit":0}}}"#)
        )
        let from = day(2026, 1, 5).timeIntervalSinceReferenceDate
        let to = day(2026, 2, 10).timeIntervalSinceReferenceDate
        XCTAssertEqual(
            try translate(
                #"{"type":{"modificationDateRange":{"fromDate":\#(from),"toDate":\#(to)}}}"#
            ),
            #"account:"iCloud" AND (modified:>=2026-01-05 AND modified:<=2026-02-10)"#
        )
    }

    func testMonthsBeforeClampsToTheTargetMonth() {
        XCTAssertEqual(workspaceDayString(workspaceMonthsBefore(day(2026, 3, 31), months: 1)), "2026-02-28")
        XCTAssertEqual(workspaceDayString(workspaceMonthsBefore(day(2026, 6, 15), months: 12)), "2025-06-15")
    }

    // MARK: - Counts and activity

    func testWorkspaceCountsOverFakeCandidates() {
        let today = day(2026, 6, 15)
        var a = candidate("A", pk: 1, created: day(2025, 1, 1), modified: today, pinned: true)
        a.hasChecklist = true
        a.hasAttachment = true
        a.isShared = true
        var b = candidate("B", pk: 2, modified: day(2026, 6, 12), locked: true)
        b.hasChecklist = false
        let c = candidate("C", pk: 3, modified: day(2026, 6, 5))
        var d = candidate("D", pk: 4, modified: today, deleted: true)
        d.hasChecklist = true
        var e = candidate("E", pk: 5)
        e.isShared = true
        e.isQuick = true
        let counts = workspaceCounts(candidates: [a, b, c, d, e], today: today)
        XCTAssertEqual(counts["all"]?.intValue, 4)
        XCTAssertEqual(counts["pinned"]?.intValue, 1)
        XCTAssertEqual(counts["today"]?.intValue, 1)
        XCTAssertEqual(counts["week"]?.intValue, 2)
        XCTAssertEqual(counts["checklists"]?.intValue, 1)
        XCTAssertEqual(counts["attachments"]?.intValue, 1)
        XCTAssertEqual(counts["locked"]?.intValue, 1)
        XCTAssertEqual(counts["deleted"]?.intValue, 1)
        XCTAssertEqual(counts["quick"]?.intValue, 1)
        XCTAssertEqual(counts["shared"]?.intValue, 2)
    }

    func testWorkspaceActivityGridEndsTodayFromAMonday() {
        let today = day(2026, 6, 15)  // a Monday
        let activity = workspaceActivity(
            dates: [
                (created: today, modified: today),
                (created: day(2026, 6, 14), modified: nil),
                (created: day(2020, 1, 1), modified: day(2020, 1, 1)),
                (created: nil, modified: day(2025, 6, 16)),
            ],
            today: today
        )
        XCTAssertEqual(activity.created.count, 365)
        XCTAssertEqual(activity.modified.count, 365)
        XCTAssertEqual(workspaceDayString(activity.start), "2025-06-16")
        XCTAssertEqual(workspaceDayString(activity.end), "2026-06-15")
        XCTAssertEqual(activity.created.last, 1)
        XCTAssertEqual(activity.modified.last, 1)
        XCTAssertEqual(activity.created[363], 1)
        XCTAssertEqual(activity.modified.first, 1)
        XCTAssertEqual(activity.created.reduce(0, +), 2)
    }

    // MARK: - Views, sorting, paging

    func testListPagingByModifiedUsesTheEngineCursorShape() throws {
        let sorted = workspaceSortedCandidates(
            [
                candidate("A", pk: 1, modified: day(2026, 6, 10)),
                candidate("B", pk: 2, modified: day(2026, 6, 12)),
                candidate("C", pk: 3, modified: day(2026, 6, 12)),
            ],
            sort: "modified"
        )
        // Newest first; the shared day breaks by row key descending.
        XCTAssertEqual(sorted.map(\.identifier), ["C", "B", "A"])
        let first = try workspaceListPage(sorted: sorted, sort: "modified", cursor: nil, limit: 2)
        XCTAssertEqual(first.items.map(\.identifier), ["C", "B"])
        let cursor = first.nextCursor
        XCTAssertEqual(cursor.map { $0.hasPrefix("v1:m:") }, true)
        XCTAssertEqual(cursor.map { $0.hasSuffix(":2") }, true)
        let second = try workspaceListPage(sorted: sorted, sort: "modified", cursor: cursor, limit: 2)
        XCTAssertEqual(second.items.map(\.identifier), ["A"])
        XCTAssertNil(second.nextCursor)
        XCTAssertThrowsError(
            try workspaceListPage(sorted: sorted, sort: "modified", cursor: "v1:t:2", limit: 2)
        ) { error in
            XCTAssertEqual((error as? WorkspaceQueryError)?.code, "invalid_cursor")
        }
    }

    func testListPagingByTitleUsesOffsetCursor() throws {
        let sorted = workspaceSortedCandidates(
            [
                candidate("1", pk: 1, title: "banana"),
                candidate("2", pk: 2, title: "Apple"),
                candidate("3", pk: 3, title: "cherry"),
            ],
            sort: "title"
        )
        XCTAssertEqual(sorted.map(\.identifier), ["2", "1", "3"])
        let first = try workspaceListPage(sorted: sorted, sort: "title", cursor: nil, limit: 2)
        XCTAssertEqual(first.nextCursor, "v1:t:2")
        let second = try workspaceListPage(sorted: sorted, sort: "title", cursor: first.nextCursor, limit: 2)
        XCTAssertEqual(second.items.map(\.identifier), ["3"])
        XCTAssertNil(second.nextCursor)
    }

    func testQueryPageCoverageAndStopReasons() throws {
        func noted(_ id: String, _ pk: Int, _ title: String, known: Bool = true) -> WorkspaceCandidate {
            var note = candidate(id, pk: pk, title: title, modified: day(2026, 6, 10))
            note.bodyKnown = known
            var view = BooleanNoteView()
            view.title = title
            view.body = title.lowercased().contains("apple") ? "an apple note" : "other"
            note.view = view
            return note
        }
        let sorted = workspaceSortedCandidates(
            [
                noted("A", 1, "Apple one"),
                noted("B", 2, "Banana"),
                noted("C", 3, "Apple two", known: false),
                noted("D", 4, "Cherry"),
                noted("E", 5, "Apple three"),
            ],
            sort: "modified"
        )
        let query = try parseBooleanNoteQuery("apple")
        let full = try workspaceQueryPage(
            sorted: sorted,
            query: query,
            sort: "modified",
            cursor: nil,
            limit: 2,
            scanLimit: 10_000
        )
        XCTAssertEqual(full.items.map(\.identifier), ["E", "C"])
        XCTAssertEqual(full.coverage["stopReason"]?.stringValue, "result_limit")
        XCTAssertEqual(full.coverage["returnedNotes"]?.intValue, 2)
        XCTAssertEqual(full.coverage["candidateNotes"]?.intValue, 5)

        let capped = try workspaceQueryPage(
            sorted: sorted,
            query: query,
            sort: "modified",
            cursor: nil,
            limit: 10,
            scanLimit: 1
        )
        XCTAssertEqual(capped.coverage["stopReason"]?.stringValue, "scan_limit")
        XCTAssertEqual(capped.coverage["scannedNotes"]?.intValue, 1)
        XCTAssertEqual(capped.coverage["unexaminedNotes"]?.intValue, 4)
        XCTAssertNotNil(capped.nextCursor)

        let none = try workspaceQueryPage(
            sorted: sorted,
            query: try parseBooleanNoteQuery("zzzznomatch"),
            sort: "modified",
            cursor: nil,
            limit: 10,
            scanLimit: 10_000
        )
        XCTAssertEqual(none.coverage["stopReason"]?.stringValue, "complete")
        XCTAssertNil(none.nextCursor)
        XCTAssertEqual(none.coverage["bodyUnavailableNotes"]?.intValue, 1)
    }

    func testListItemShape() {
        var note = candidate(
            "NOTE-UUID",
            pk: 42,
            title: "Trip",
            snippet: "Pack bags",
            created: day(2026, 1, 1),
            modified: day(2026, 6, 1),
            pinned: true
        )
        note.folderIdentifier = "FOLDER-UUID"
        note.folderID = 7
        note.folderName = "Work"
        note.accountName = "iCloud"
        note.hasChecklist = true
        note.hasAttachment = true
        note.attachmentCount = 2
        note.checklistDone = 1
        note.checklistTotal = 3
        note.tags = ["travel"]
        note.bodyPreview = "Pack bags and go"
        let item = workspaceListItem(note).objectValue
        XCTAssertEqual(item?["id"]?.intValue, 42)
        XCTAssertEqual(item?["identifier"]?.stringValue, "NOTE-UUID")
        XCTAssertEqual(item?["titleSource"]?.stringValue, "title")
        XCTAssertEqual(item?["folderId"]?.intValue, 7)
        XCTAssertEqual(item?["folder"]?.stringValue, "Work")
        XCTAssertEqual(item?["folderIdentifier"]?.stringValue, "FOLDER-UUID")
        XCTAssertEqual(item?["modifiedCheckpoint"]?.stringValue?.hasPrefix("apple:"), true)
        XCTAssertEqual(item?["tags"]?.arrayValue?.first?.stringValue, "travel")
        XCTAssertEqual(item?["thumb"]?.isNull, true)
        XCTAssertEqual(item?["checklist"]?.objectValue?["done"]?.intValue, 1)
        XCTAssertEqual(item?["checklist"]?.objectValue?["total"]?.intValue, 3)
        XCTAssertEqual(item?["deepLink"]?.stringValue, "applenotes://showNote?identifier=NOTE-UUID")
    }

    func testOutlineAndChecklistItemsFromBlocks() {
        let blocks: [Value] = [
            .object(["style": .string("title"), "text": .string("Trip")]),
            .object(["style": .string("body"), "text": .string("Pack")]),
            .object(["style": .string("heading"), "text": .string("Gear")]),
            .object(["style": .string("checklist"), "text": .string(""), "checked": .bool(false)]),
            .object(["style": .string("checklist"), "text": .string("Boots"), "checked": .bool(true)]),
            .object(["style": .string("subheading"), "text": .string("  ")]),
        ]
        let outline = workspaceOutline(blocks: blocks)
        XCTAssertEqual(outline.count, 2)
        XCTAssertEqual(outline.first?.objectValue?["level"]?.intValue, 1)
        XCTAssertEqual(outline.last?.objectValue?["blockIndex"]?.intValue, 2)
        let items = workspaceChecklistItems(blocks: blocks)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.objectValue?["index"]?.intValue, 0)
        XCTAssertEqual(items.first?.objectValue?["blockIndex"]?.intValue, 3)
        XCTAssertEqual(items.last?.objectValue?["checked"]?.boolValue, true)
        XCTAssertEqual(items.last?.objectValue?["blockIndex"]?.intValue, 4)
    }

    // MARK: - Mentions

    func testMentionsPreferTitlePrefixesThenContains() {
        let items = workspaceMentionItems(
            notes: [
                WorkspaceMentionNote(identifier: "U1", title: "Pineapple recipes", snippet: nil, folderName: "Food"),
                WorkspaceMentionNote(identifier: "U2", title: "Apple pie", snippet: nil, folderName: nil),
                WorkspaceMentionNote(identifier: "U3", title: "applesauce", snippet: nil, folderName: "Food"),
                WorkspaceMentionNote(identifier: "U4", title: "Banana", snippet: nil, folderName: nil),
            ],
            folders: [
                WorkspaceMentionFolder(identifier: "F1", name: "Apple Orchard", kind: "folder"),
                WorkspaceMentionFolder(identifier: "F2", name: "Orchard", kind: "smartFolder"),
            ],
            query: "apple"
        )
        let uris = items.compactMap { $0.objectValue?["uri"]?.stringValue }
        XCTAssertEqual(
            uris,
            ["notesctl://note/U2", "notesctl://note/U3", "notesctl://note/U1", "notesctl://folder/F1"]
        )
        XCTAssertEqual(items.first?.objectValue?["description"]?.stringValue, "Notes")
    }

    func testMentionsFallBackToSnippetAndCapFolders() {
        let folders = (0 ..< 10).map {
            WorkspaceMentionFolder(identifier: "F\($0)", name: "Folder \($0)", kind: "folder")
        }
        let items = workspaceMentionItems(
            notes: [WorkspaceMentionNote(identifier: "U9", title: "", snippet: "First line\nsecond", folderName: nil)],
            folders: folders,
            query: ""
        )
        XCTAssertEqual(items.first?.objectValue?["name"]?.stringValue, "First line")
        XCTAssertEqual(items.filter { $0.objectValue?["uri"]?.stringValue?.contains("folder") == true }.count, 8)
    }

    // MARK: - Images

    func testImageIdentifierListDeduplicatesAndCaps() {
        XCTAssertEqual(
            workspaceIdentifierList([" A ", "A", "B", "", "C"], maximum: 2),
            ["A", "B"]
        )
    }

    func testImageDecisions() {
        let mib = 1024 * 1024
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: 1 * mib, mimeType: "image/jpeg", size: "large"),
            .passthrough
        )
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: 1 * mib, mimeType: "image/tiff", size: "large"),
            .omit(reason: "not_image")
        )
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: 20 * mib, mimeType: "image/jpeg", size: "large"),
            .downscale(maxDimension: 2048)
        )
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: 100 * mib, mimeType: "image/jpeg", size: "large"),
            .omit(reason: "too_large")
        )
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: 1 * mib, mimeType: "image/png", size: "small"),
            .downscale(maxDimension: 512)
        )
        XCTAssertEqual(
            workspaceImageDecision(fileBytes: nil, mimeType: nil, size: "small"),
            .omit(reason: "not_found")
        )
    }

    func testImageBudgetOmitsWhatDoesNotFitAndKeepsLaterSmallerOnes() {
        let budget = workspaceImageBudget(
            encodedLengths: [("a", 100), ("b", 250), ("c", 50)],
            budget: 200
        )
        XCTAssertEqual(budget.included, ["a", "c"])
        XCTAssertEqual(budget.omitted, ["b"])
    }

    // MARK: - Scripting ids

    func testPrimaryKeyParsesFromScriptingIDs() {
        XCTAssertEqual(workspacePrimaryKey(inScriptID: "x-coredata://STORE/ICNote/p42"), 42)
        XCTAssertEqual(workspacePrimaryKey(inScriptID: "x-coredata://STORE/ICFolder/p7"), 7)
        XCTAssertNil(workspacePrimaryKey(inScriptID: "NOTE-UUID"))
        XCTAssertEqual(
            workspaceScriptID(storeUUID: "STORE", kind: .note, primaryKey: 42),
            "x-coredata://STORE/ICNote/p42"
        )
    }
}
