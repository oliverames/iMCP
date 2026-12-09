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

        func tool(named name: String) -> Tool {
            Tool(
                name: name,
                description: "fake",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(title: name, readOnlyHint: false, openWorldHint: false)
            ) { arguments in
                self.received[name, default: []].append(arguments)
                if let error = self.error { throw error }
                let result: Value = .object(["native": .string(name)])
                return result
            }
        }

        func dispatcher(store: NotesWorkspaceJournalStore) -> NotesWorkspaceMutateDispatcher {
            let names = [
                "notes_pin", "notes_delete", "notes_add_attachment", "notes_edit", "notes_move",
            ]
            return NotesWorkspaceMutateDispatcher(
                toolsProvider: { names.map { self.tool(named: $0) } },
                journal: store
            )
        }

        func calls(to name: String) -> Int { received[name]?.count ?? 0 }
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

    func testDispatcherFreesTheIDWhenCancelled() async throws {
        let fake = FakeNativeTools()
        fake.error = CancellationError()
        let store = NotesWorkspaceJournalStore(file: journalFile())
        let dispatcher = fake.dispatcher(store: store)
        do {
            _ = try await dispatcher.run(
                operationID: "operation-can1",
                tool: "notes_pin_by_uuid",
                arguments: pinArguments
            )
            XCTFail("a cancelled change must throw")
        } catch is CancellationError {
            // expected
        }
        XCTAssertTrue(store.entries().isEmpty)
        fake.error = nil
        let retried = try await dispatcher.run(
            operationID: "operation-can1",
            tool: "notes_pin_by_uuid",
            arguments: pinArguments
        )
        XCTAssertFalse(retried.isError)
        XCTAssertEqual(fake.calls(to: "notes_pin"), 2)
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

    func testChangeKindsThatHaveNoNativePairAreRefused() {
        for (tool, arguments) in [
            (
                "notes_preview_drawing",
                ["note_uuid": .string("N"), "folder_identifier": .string("F"), "svg": .string("<svg/>")]
                    as [String: Value]
            ),
            (
                "notes_apply_prune_table",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "orphan_attachment": .string("O"), "visible_table": .string("V"),
                    "revision_before": .string("r"),
                ] as [String: Value]
            ),
            (
                "notes_apply_change",
                [
                    "note_uuid": .string("N"), "folder_identifier": .string("F"),
                    "kind": .string("add_table"),
                    "change": .object(["rows": .array([.array([.string("a")])])]),
                    "revision_before": .string("r"),
                ] as [String: Value]
            ),
        ] {
            XCTAssertThrowsError(try plan(tool, arguments)) { error in
                XCTAssertEqual((error as? WorkspaceMutateError)?.code, "unsupported_change", tool)
            }
        }
        // The supported change kinds plan onto notes_edit.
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
        // A highlight without a match has nothing for notes_edit to name.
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
