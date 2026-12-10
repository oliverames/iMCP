import Foundation
import MCP
import XCTest

final class NotesPrivateTests: XCTestCase {
    private let id = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICNote/p123"
    private let other = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICNote/p456"

    private func request(_ tool: String, _ args: [String: Any]) throws -> NotesPrivate.Request {
        try NotesPrivate.request(tool: tool, arguments: args)
    }

    private func failure(_ tool: String, _ args: [String: Any]) -> NotesPrivate.Failure? {
        do {
            _ = try request(tool, args)
            return nil
        } catch { return error as? NotesPrivate.Failure }
    }

    private func suite() -> UserDefaults {
        let defaults = TestDefaults.suite(named: "NotesPrivateTests.\(UUID().uuidString)")!
        // Most tests here start with the features off; the default (on) has its own test.
        defaults.set(false, forKey: NotesPrivate.settingKey)
        return defaults
    }

    // MARK: Gates

    func testPrivateFeaturesAreOnByDefaultAndAChoiceToTurnThemOffStays() {
        let defaults = TestDefaults.suite(named: "NotesPrivateTests.\(UUID().uuidString)")!
        XCTAssertTrue(NotesPrivate.isEnabled(defaults: defaults))
        defaults.set(false, forKey: NotesPrivate.settingKey)
        XCTAssertFalse(NotesPrivate.isEnabled(defaults: defaults))
        defaults.set(true, forKey: NotesPrivate.settingKey)
        XCTAssertTrue(NotesPrivate.isEnabled(defaults: defaults))
    }

    func testRunRefusesWhileOff() async {
        do {
            _ = try await NotesPrivate.run(tool: "notes_structure", arguments: ["id": id], defaults: suite())
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "private_disabled")
            XCTAssertTrue(error.message.contains("Private Notes features"))
        } catch { XCTFail("\(error)") }
    }

    func testWritesNeedTheChangeSettingToo() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_pin",
                arguments: ["id": id, "pinned": true],
                defaults: defaults
            )
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "writes_disabled")
        } catch { XCTFail("\(error)") }
    }

    func testReadsDoNotNeedTheChangeSetting() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        do {
            // Gets past both gates and reaches the bridge, which is not in the test target.
            _ = try await NotesPrivate.run(tool: "notes_structure", arguments: ["id": id], defaults: defaults)
            XCTFail("expected bridge_missing")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "bridge_missing")
        } catch { XCTFail("\(error)") }
    }

    func testStructureReportsTheUploadStateAndUnknownWhenTheBridgeCouldNotRead() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        let read = try await NotesPrivate.run(
            tool: "notes_structure",
            arguments: ["id": id],
            defaults: defaults,
            bridge: { _ in
                [
                    "cloudSync": [
                        "notePending": false, "attachmentsPending": 0, "everPushed": true, "inICloudAccount": true,
                    ]
                ]
            }
        )
        let sync = try XCTUnwrap(read["cloudSync"] as? [String: Any])
        XCTAssertEqual(sync["uploadPending"] as? Bool, false)
        XCTAssertEqual(sync["everPushed"] as? Bool, true)

        let silent = try await NotesPrivate.run(
            tool: "notes_structure",
            arguments: ["id": id],
            defaults: defaults,
            bridge: { _ in [:] }
        )
        let unknown = try XCTUnwrap(silent["cloudSync"] as? [String: Any])
        XCTAssertEqual(unknown["uploadPending"] as? String, "unknown")
        XCTAssertEqual(unknown["notePending"] as? String, "unknown")
    }

    func testSyncStatusIsRefusedWhileOffAndNeverTouchesTheBridge() async {
        do {
            _ = try await NotesPrivate.syncStatus(
                defaults: suite(),
                bridge: { _ in
                    XCTFail("bridge called"); return [:]
                }
            )
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "private_disabled")
        } catch { XCTFail("\(error)") }
    }

    func testSyncStatusTotalsTheAccountsAndAsksForTheReadAction() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        var asked: String?
        let status = try await NotesPrivate.syncStatus(
            defaults: defaults,
            bridge: { request in
                asked = request.action
                return [
                    "accounts": [
                        [
                            "account": "iCloud", "notes": 10, "uploadPending": 2, "notePending": 1,
                            "attachmentsPending": 3, "unknown": 1,
                        ],
                        [
                            "account": "On My Mac", "notes": 4, "uploadPending": 0, "notePending": 0,
                            "attachmentsPending": 0, "unknown": "bad",
                        ],
                        ["notes": 99],
                    ],
                    "truncated": true,
                ]
            }
        )
        XCTAssertEqual(asked, "sync.status")
        let accounts = try XCTUnwrap(status["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.map { $0["account"] as? String }, ["iCloud", "On My Mac"])
        XCTAssertEqual(accounts[0]["uploadPending"] as? Int, 2)
        // A count that isn't one is 0, not carried through.
        XCTAssertEqual(accounts[1]["unknown"] as? Int, 0)
        let total = try XCTUnwrap(status["total"] as? [String: Int])
        XCTAssertEqual(total["notes"], 14)
        XCTAssertEqual(total["uploadPending"], 2)
        XCTAssertEqual(total["attachmentsPending"], 3)
        XCTAssertEqual(status["truncated"] as? Bool, true)
        // The summary is the kind of object a tool result carries.
        XCTAssertNoThrow(try NotesPrivateArguments.value(status))
    }

    func testValidationHappensBeforeTheBridge() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_pin",
                arguments: ["id": "nope", "pinned": true],
                defaults: defaults
            )
            XCTFail("expected invalid_id")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "invalid_id")
        } catch { XCTFail("\(error)") }
    }

    func testWhichCallsWrite() {
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_structure", arguments: [:]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_native_tags", arguments: ["action": "list"]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_native_tags", arguments: ["action": "add"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_checklist", arguments: ["action": "get"]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_checklist", arguments: ["action": "set"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "get"]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "create"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_link", arguments: ["action": "get"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_link", arguments: ["action": "list"]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_link", arguments: ["action": "insert"]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_pin", arguments: [:]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_append_rich", arguments: [:]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_create_markdown", arguments: [:]))
    }

    func testUnknownAndPaddedActionsFailClosed() {
        for tool in NotesPrivate.readActions.keys {
            XCTAssertTrue(NotesPrivate.isWrite(tool: tool, arguments: [:]), tool)
            XCTAssertTrue(NotesPrivate.isWrite(tool: tool, arguments: ["action": "delete"]), tool)
            XCTAssertTrue(NotesPrivate.isWrite(tool: tool, arguments: ["action": 1]), tool)
        }
        // Validation trims and lowercases the action, so the write check has to as well.
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_checklist", arguments: ["action": " Set\n"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_checklist", arguments: ["action": " Get\n"]))
    }

    // MARK: "Allow tools that make changes" off

    private struct PrivateNotes: Service, @unchecked Sendable {
        let defaults: UserDefaults
        var tools: [Tool] { return NotesPrivateTools.all(defaults: defaults) }
        var writesEnabledByDefault: Bool { false }
    }

    private func setWrites(_ isEnabled: Bool, for service: PrivateNotes) {
        // The service's gate and the private tools' own check read the setting of `NotesService`.
        // The stand-in service has another name, so set both.
        NotesWriteTools.setWritesEnabled(isEnabled, in: service.defaults)
        ServiceWrites.setEnabled(isEnabled, serviceID: service.serviceID, defaults: service.defaults)
    }

    /// Private features on, so a call that passes every gate ends at the bridge,
    /// which is not in the test target.
    private func privateNotes(writes: Bool) -> PrivateNotes {
        let service = PrivateNotes(defaults: suite())
        service.defaults.set(true, forKey: NotesPrivate.settingKey)
        setWrites(writes, for: service)
        return service
    }

    /// The code of the error that a call through the app's write gate ends with.
    private func outcome(
        _ tool: Tool,
        _ arguments: [String: Value],
        in service: PrivateNotes,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil
    ) async -> String {
        do {
            _ = try await ToolCallApproval.execute(
                tool: tool,
                in: service,
                arguments: arguments,
                clientName: nil,
                defaults: service.defaults,
                isToolAllowed: isToolAllowed
            )
            return "ran"
        } catch is ToolNotAllowedError {
            return "not_allowed"
        } catch is WritesDisabledError {
            return "refused"
        } catch let error as NotesPrivate.Failure {
            return error.code
        } catch {
            return "\(error)"
        }
    }

    private func actionNames(_ tool: Tool) throws -> [String]? {
        let data = try JSONEncoder().encode(tool.inputSchema)
        let schema = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let action = (schema?["properties"] as? [String: Any])?["action"] as? [String: Any]
        return action?["enum"] as? [String]
    }

    private var writeCalls: [(String, [String: Value])] {
        let note: Value = .string(id)
        return [
            ("notes_native_tags", ["action": "add", "id": note, "tags": ["a"]]),
            ("notes_native_tags", ["action": "remove", "id": note, "tags": ["a"]]),
            ("notes_native_tags", ["action": "replace", "id": note, "old": "a", "new": "b"]),
            ("notes_checklist", ["action": "add", "id": note, "items": ["a"]]),
            ("notes_checklist", ["action": "set", "id": note, "index": 0, "done": true]),
            ("notes_checklist", ["action": " SET ", "id": note, "index": 0, "done": true]),
            ("notes_table", ["action": "create", "id": note, "rows": [["a"]]]),
            ("notes_link", ["action": "insert", "id": note, "target": .string(other)]),
            ("notes_pin", ["id": note, "pinned": true]),
            ("notes_append_rich", ["id": note, "content": "a", "expectedContentHash": "0"]),
            ("notes_create_markdown", ["markdown": "a"]),
            ("notes_recover", ["id": note]),
            ("notes_create_smart_folder", ["title": "Coding", "queryJSON": .string(smartQueryText)]),
            (
                "notes_delete_smart_folder",
                [
                    "identifier": "FOLDER-UUID", "ifTitle": "Old", "ifCurrentQueryJSON": .string(smartQueryText),
                    "ifAccountIdentifier": "ACCOUNT-UUID", "ifRoot": true, "ifRevision": "sha256:abc",
                ]
            ),
            (
                "notes_edit",
                [
                    "id": note, "expectedContentHash": "0",
                    "edits": [["op": "delete_paragraph", "paragraph": ["index": 0]]],
                ]
            ),
        ]
    }

    func testWritesOffKeepsTheReadingActions() async throws {
        let service = privateNotes(writes: false)
        let listed = service.listedTools(defaults: service.defaults)
        XCTAssertEqual(
            Set(listed.map(\.name)),
            Set(NotesPrivate.readActions.keys)
                .union([
                    "notes_structure", "notes_edit", "notes_status", "notes_stored_transcript", "notes_list_drawings",
                    // Their dry runs are reads, offered the same way as notes_edit's.
                    "notes_pin", "notes_append_rich", "notes_delete_smart_folder",
                ])
        )
        for tool in listed {
            XCTAssertEqual(tool.annotations.readOnlyHint, true, tool.name)
            XCTAssertEqual(try actionNames(tool), NotesPrivate.readActions[tool.name], tool.name)
            for action in NotesPrivate.readActions[tool.name] ?? [] {
                var arguments: [String: Value] = ["action": .string(action)]
                if tool.name != "notes_native_tags" { arguments["id"] = .string(id) }
                let result = await outcome(tool, arguments, in: service)
                XCTAssertEqual(result, "bridge_missing", "\(tool.name) \(action)")
            }
        }
    }

    func testWritesOffRefusesEveryChange() async throws {
        let service = privateNotes(writes: false)
        let tools = Dictionary(uniqueKeysWithValues: service.tools.map { ($0.name, $0) })
        var calls = writeCalls
        for name in NotesPrivate.readActions.keys {
            calls.append((name, ["id": .string(id)]))
            calls.append((name, ["action": "delete", "id": .string(id)]))
            calls.append((name, ["action": 1, "id": .string(id)]))
        }
        for (name, arguments) in calls {
            let tool = try XCTUnwrap(tools[name])
            let result = await outcome(tool, arguments, in: service)
            XCTAssertEqual(result, "refused", "\(name) \(arguments)")
        }
    }

    func testWritesOnOffersEveryAction() async throws {
        let service = privateNotes(writes: true)
        let listed = service.listedTools(defaults: service.defaults)
        XCTAssertEqual(listed.count, 17)
        let tools = Dictionary(uniqueKeysWithValues: listed.map { ($0.name, $0) })
        for (name, reads) in NotesPrivate.readActions {
            let tool = try XCTUnwrap(tools[name])
            XCTAssertEqual(tool.annotations.readOnlyHint, false, name)
            let offered = try XCTUnwrap(try actionNames(tool))
            XCTAssertGreaterThan(offered.count, reads.count, name)
        }
        for (name, arguments) in writeCalls {
            let tool = try XCTUnwrap(tools[name])
            let result = await outcome(tool, arguments, in: service)
            XCTAssertEqual(result, "bridge_missing", "\(name) \(arguments)")
        }
    }

    func testChangingTheSettingBetweenListingAndCallingNeverAllowsAWriteWhileOff() async throws {
        let service = privateNotes(writes: false)
        let arguments: [String: Value] = ["action": "set", "id": .string(id), "index": 0, "done": true]

        // A definition made while writes were off stays a reader.
        let reader = NotesPrivateTools.checklist(defaults: service.defaults)
        setWrites(true, for: service)
        do {
            _ = try await reader(arguments)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "notes_checklist"))
        }

        // A definition made while writes were on is stopped by the gate once they are off.
        let writer = NotesPrivateTools.checklist(defaults: service.defaults)
        setWrites(false, for: service)
        let result = await outcome(writer, arguments, in: service)
        XCTAssertEqual(result, "refused")
    }

    func testAReadOnlyTokenCannotWriteWhenWritesAreTurnedOnMidCall() async throws {
        let service = privateNotes(writes: false)
        let turnsWritesOnMidCall: @Sendable (Tool) async -> Bool = { tool in
            let isAllowed = ToolPermissions.readOnly.allows(tool)
            NotesWriteTools.setWritesEnabled(true, in: service.defaults)
            ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: service.defaults)
            return isAllowed
        }
        for (name, arguments) in writeCalls where NotesPrivate.readActions[name] != nil {
            setWrites(false, for: service)
            let tool = try XCTUnwrap(service.tools.first { $0.name == name })
            let result = await outcome(tool, arguments, in: service, isToolAllowed: turnsWritesOnMidCall)
            XCTAssertEqual(result, "refused", "\(name) \(arguments)")

            // Writes are on now, so the token is not offered the definition that can write.
            let writer = try XCTUnwrap(service.tools.first { $0.name == name })
            let later = await outcome(writer, arguments, in: service) { ToolPermissions.readOnly.allows($0) }
            XCTAssertEqual(later, "not_allowed", "\(name) \(arguments)")
        }
    }

    // MARK: Bridge rules

    /// Sends a message to the rules that `NotesSharedBridge.m` applies.
    private func rules(_ selector: String, _ argument: Any) throws -> Any? {
        let target = try XCTUnwrap(NSClassFromString("IMCPNotesRules")) as AnyObject
        let reply = target.perform(Selector((selector)), with: argument)
        return reply?.takeUnretainedValue()
    }

    func testChecklistIndexCountsChecklistItemsNotParagraphs() throws {
        let blocks: [[String: Any]] = [
            ["index": 0, "style": "title", "text": "Trip"],
            ["index": 1, "style": "checklist", "text": "Buy milk", "done": false, "checklistItemId": "A"],
            ["index": 2, "style": "body", "text": "Later"],
            ["index": 3, "style": "checklist", "text": "Call dentist", "done": true],
        ]
        let reply = try rules("checklistItemsFromBlocks:", blocks)
        let items = try XCTUnwrap(reply as? [[String: Any]])
        // `index` is what `set` takes: the position among checklist items, whatever surrounds them.
        XCTAssertEqual(items.map { $0["index"] as? Int }, [0, 1])
        XCTAssertEqual(items.map { $0["paragraph"] as? Int }, [1, 3])
        XCTAssertEqual(items.map { $0["text"] as? String }, ["Buy milk", "Call dentist"])
        XCTAssertEqual(items.map { $0["done"] as? Bool }, [false, true])
        XCTAssertEqual(items[0]["id"] as? String, "A")
        XCTAssertTrue(items[1]["id"] is NSNull)
    }

    func testARevisionTracksTheTextTheDateAndChecklistState() throws {
        let target = try XCTUnwrap(NSClassFromString("IMCPNotesRules")) as AnyObject
        typealias Digest = @convention(c) (AnyObject, Selector, NSString, NSDate, NSArray) -> NSString
        let selector = Selector(("revisionOfText:modified:blocks:"))
        let method = try XCTUnwrap(class_getClassMethod(NSClassFromString("IMCPNotesRules"), selector))
        let digest = unsafeBitCast(method_getImplementation(method), to: Digest.self)
        func revision(_ text: String = "Milk", at seconds: Double = 1, done: Bool = false) -> String {
            let blocks: NSArray = [["index": 0, "style": "checklist", "text": text, "done": done]]
            let date = NSDate(timeIntervalSinceReferenceDate: seconds)
            return digest(target, selector, text as NSString, date, blocks) as String
        }
        XCTAssertEqual(revision(), revision())
        XCTAssertEqual(revision().count, 64)
        XCTAssertNotEqual(revision(), revision("Eggs"))
        XCTAssertNotEqual(revision(), revision(at: 2))
        XCTAssertNotEqual(revision(), revision(done: true))
    }

    private final class StandInNoteData: NSObject {
        @objc var data: Data?
        init(_ data: Data?) { self.data = data }
    }

    private final class StandInNote: NSObject {
        @objc var needsInitialFetchFromCloud: Bool
        @objc var noteData: StandInNoteData?
        init(needsInitialFetchFromCloud: Bool = false, noteData: StandInNoteData?) {
            self.needsInitialFetchFromCloud = needsInitialFetchFromCloud
            self.noteData = noteData
        }
    }

    private func bodyProblem(_ note: NSObject) throws -> String? {
        (try rules("bodyProblemForNote:", note) as? [String: String])?["code"]
    }

    func testANoteWithoutItsTextIsNotSaved() throws {
        let text = StandInNoteData(Data([1]))
        XCTAssertNil(try bodyProblem(StandInNote(noteData: text)))
        for note in [
            StandInNote(needsInitialFetchFromCloud: true, noteData: text),
            StandInNote(noteData: nil),
            StandInNote(noteData: StandInNoteData(nil)),
            StandInNote(noteData: StandInNoteData(Data())),
        ] {
            XCTAssertEqual(try bodyProblem(note), "note_not_downloaded")
        }
        // If Apple removes what this reads, nothing is saved.
        XCTAssertEqual(try bodyProblem(NSObject()), "notes_private_changed")
    }

    // MARK: Note ids

    func testNoteIdentifierForms() throws {
        XCTAssertEqual(try NotesPrivate.noteIdentifier(id), id)
        let uuid = "8F3C2D10-1111-4222-8333-444455556666"
        XCTAssertEqual(try NotesPrivate.noteIdentifier(uuid), uuid)
        XCTAssertEqual(try NotesPrivate.noteIdentifier("notes://showNote?identifier=\(uuid)"), uuid)
        XCTAssertEqual(try NotesPrivate.noteIdentifier("  \(uuid)\n"), uuid)
        XCTAssertThrowsError(try NotesPrivate.noteIdentifier("x-coredata://X/ICFolder/p1"))
        XCTAssertThrowsError(try NotesPrivate.noteIdentifier("hello"))
        XCTAssertThrowsError(try NotesPrivate.noteIdentifier("notes://showNote?identifier=nope"))
    }

    func testUnknownPropertiesAreRefused() {
        XCTAssertEqual(failure("notes_pin", ["id": id, "pinned": true, "extra": 1])?.code, "unknown_property")
        XCTAssertEqual(failure("notes_nope", [:])?.code, "unknown_tool")
    }

    // MARK: Structure and pin

    func testStructureRequest() throws {
        let r = try request("notes_structure", ["id": id, "blocks": true])
        XCTAssertEqual(r.action, "structure")
        XCTAssertEqual(r.args["id"] as? String, id)
        XCTAssertEqual(r.args["blocks"] as? Bool, true)
        XCTAssertEqual(try request("notes_structure", ["id": id]).args["blocks"] as? Bool, false)
    }

    func testPinRequest() throws {
        let r = try request("notes_pin", ["id": id, "pinned": false, "expected_pinned": true])
        XCTAssertEqual(r.action, "pin")
        XCTAssertEqual(r.args["pinned"] as? Bool, false)
        XCTAssertEqual(r.args["expectedPinned"] as? Bool, true)
        XCTAssertEqual(failure("notes_pin", ["id": id])?.code, "missing_pinned")
        XCTAssertEqual(failure("notes_pin", ["id": id, "pinned": "yes"])?.code, "invalid_pinned")
    }

    // MARK: Expected content

    func testTheContentHashIsKeptOutOfTheBridgesArguments() throws {
        let hash = "abc"
        let writes: [(String, [String: Any])] = [
            ("notes_append_rich", ["id": id, "content": "a"]),
            ("notes_checklist", ["action": "add", "id": id, "items": ["a"]]),
            ("notes_checklist", ["action": "set", "id": id, "index": 0, "done": true]),
            ("notes_table", ["action": "create", "id": id, "rows": [["a"]]]),
            ("notes_link", ["action": "insert", "id": id, "target": other]),
            ("notes_native_tags", ["action": "add", "id": id, "tags": ["a"]]),
            ("notes_native_tags", ["action": "remove", "id": id, "tags": ["a"]]),
            ("notes_native_tags", ["action": "replace", "id": id, "old": "a", "new": "b"]),
        ]
        for (tool, arguments) in writes {
            var arguments = arguments
            arguments["expectedContentHash"] = hash
            let r = try request(tool, arguments)
            // Only the note that changes is held, never a link's target.
            XCTAssertEqual(r.expectedHashes, [id: hash], "\(tool) \(arguments)")
            XCTAssertNil(r.args["expectedContentHash"], tool)
        }
    }

    func testOnlyTheRichAppendRequiresAContentHash() throws {
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "a"])?.code,
            "missing_expectedContentHash"
        )
        XCTAssertEqual(
            try request("notes_checklist", ["action": "add", "id": id, "items": ["a"]]).expectedHashes,
            [:]
        )
    }

    func testTheRichAppendUnguardedSkipsTheHashCheckAndRefusesGuardedMixes() throws {
        // The engine's --unguarded, for its append/prepend commands: the write goes ahead
        // with nothing holding it to the text as read, and the bridge gets no hash.
        let unguarded = try request("notes_append_rich", ["id": id, "content": "a", "unguarded": true])
        XCTAssertEqual(unguarded.expectedHashes, [:])
        XCTAssertNil(unguarded.args["unguarded"])
        for arguments in [
            ["id": id, "content": "a", "unguarded": true, "expectedContentHash": "abc"] as [String: Any],
            ["id": id, "content": "a", "unguarded": true, "dryRun": true] as [String: Any],
        ] {
            XCTAssertEqual(failure("notes_append_rich", arguments)?.code, "invalid_arguments")
        }
    }

    func testReadsTakeNoContentHash() {
        for (tool, actions) in NotesPrivate.readActions {
            for action in actions {
                let arguments: [String: Any] = ["action": action, "id": id, "expectedContentHash": "a"]
                XCTAssertEqual(failure(tool, arguments)?.code, "invalid_arguments", "\(tool) \(action)")
            }
        }
    }

    func testStoredTranscriptRequestsTheBridgeReadAction() throws {
        let plain = try request("notes_stored_transcript", ["id": id])
        XCTAssertEqual(plain.action, "transcript.get")
        XCTAssertEqual(plain.args["id"] as? String, id)
        XCTAssertNil(plain.args["attachmentIdentifier"])
        XCTAssertEqual(
            try request("notes_stored_transcript", ["id": id, "attachmentIdentifier": "ATT-1"])
                .args["attachmentIdentifier"] as? String,
            "ATT-1"
        )
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_stored_transcript", arguments: ["id": id]))
        XCTAssertEqual(
            failure("notes_stored_transcript", ["id": id, "action": "list"])?.code,
            "unknown_property"
        )
    }

    func testListDrawingsRequestsTheBridgeReadAction() throws {
        let plain = try request("notes_list_drawings", ["id": id])
        XCTAssertEqual(plain.action, "drawing.get")
        XCTAssertEqual(plain.args["id"] as? String, id)
        XCTAssertNil(plain.args["attachmentIdentifier"])
        XCTAssertEqual(
            try request("notes_list_drawings", ["id": id, "attachmentIdentifier": "ATT-1"])
                .args["attachmentIdentifier"] as? String,
            "ATT-1"
        )
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_list_drawings", arguments: ["id": id]))
        XCTAssertEqual(
            failure("notes_list_drawings", ["id": id, "action": "list"])?.code,
            "unknown_property"
        )
    }

    func testListDrawingsShapesEachDrawingAndTheJoinedSVG() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        let stroke: [String: Any] = [
            "inkType": "com.apple.ink.pen",
            "color": ["red": 255, "green": 0, "blue": 0, "alpha": 1] as [String: Any],
            "width": 2,
            "points": [
                ["x": 0, "y": 0] as [String: Any],
                ["x": 10, "y": 10] as [String: Any],
            ],
        ]
        var seenAction: String?
        let bridge: NotesPrivate.Bridge = { request in
            seenAction = request.action
            return [
                "id": "note-1",
                "drawings": [
                    [
                        "attachmentIdentifier": "D1", "uti": "com.apple.drawing.2", "kind": "drawing",
                        "strokeCount": 1, "strokes": [stroke], "vectorDecode": "working",
                    ] as [String: Any],
                    [
                        "attachmentIdentifier": "P1", "uti": "com.apple.paper", "kind": "paper",
                        "strokeCount": 1, "strokes": [stroke], "vectorDecode": "strokes-only",
                    ] as [String: Any],
                    [
                        "attachmentIdentifier": "P2", "uti": "com.apple.paper", "kind": "paper",
                        "strokeCount": 0, "strokes": [Any](), "vectorDecode": "raster-fallback",
                        "error":
                            "No vector strokes could be read for this Paper drawing, and its fallback image is not returned as SVG.",
                    ] as [String: Any],
                ] as [Any],
            ]
        }
        let result = try await NotesPrivate.run(
            tool: "notes_list_drawings",
            arguments: ["id": id],
            defaults: defaults,
            bridge: bridge
        )
        XCTAssertEqual(seenAction, "drawing.get")
        XCTAssertEqual(result["drawingCount"] as? Int, 3)
        let entries = try XCTUnwrap(result["drawings"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 3)
        let firstSVG = try XCTUnwrap(entries[0]["svg"] as? String)
        XCTAssertTrue(firstSVG.contains("<path d=\"M 0 0 L 10 10\""), firstSVG)
        XCTAssertNotNil(entries[1]["svg"] as? String)
        // The Paper attachment with no strokes contributes no SVG at all:
        // its fallback image is never rendered as if it were vector.
        XCTAssertNil(entries[2]["svg"] as? String)
        let joined = try XCTUnwrap(result["svg"] as? String)
        XCTAssertTrue(joined.contains("<g transform=\"translate(0 0)\">"), joined)
        XCTAssertTrue(joined.contains("<g transform=\"translate(0 28)\">"), joined)
    }

    func testListDrawingsLegacyRecoveredStrokesKeepDecodePathAndGainSVG() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        let stroke: [String: Any] = [
            "inkType": "com.apple.ink.pen",
            "color": ["red": 0, "green": 0, "blue": 255, "alpha": 1] as [String: Any],
            "width": 3,
            "points": [
                ["x": 1, "y": 2] as [String: Any],
                ["x": 11, "y": 12] as [String: Any],
            ],
        ]
        let bridge: NotesPrivate.Bridge = { _ in
            [
                "id": "note-1",
                "drawings": [
                    [
                        "attachmentIdentifier": "P1", "uti": "com.apple.paper", "kind": "paper",
                        "strokeCount": 1, "strokes": [stroke], "vectorDecode": "strokes-only",
                        "decodePath": "legacy-pkdrawing-reference", "bestEffort": true,
                        "bundlePath": "/store/Accounts/A/Paper/Bundles/P1.bundle",
                    ] as [String: Any]
                ] as [Any],
            ]
        }
        let result = try await NotesPrivate.run(
            tool: "notes_list_drawings",
            arguments: ["id": id],
            defaults: defaults,
            bridge: bridge
        )
        let entries = try XCTUnwrap(result["drawings"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        let svg = try XCTUnwrap(entries[0]["svg"] as? String)
        XCTAssertTrue(svg.contains("<path d=\"M 1 2 L 11 12\""), svg)
        XCTAssertEqual(entries[0]["decodePath"] as? String, "legacy-pkdrawing-reference")
        XCTAssertEqual(entries[0]["bestEffort"] as? Bool, true)
        XCTAssertEqual(entries[0]["vectorDecode"] as? String, "strokes-only")
        XCTAssertEqual(result["drawingCount"] as? Int, 1)
    }

    func testListDrawingsRasterFallbackPDFKeepsPayloadAndGainsNoSVG() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        let bundle: [String: Any] = [
            "bundlePath": "/store/Accounts/A/Paper/Bundles/P2.bundle",
            "databasePath": "/store/Accounts/A/Paper/Bundles/P2.bundle/Database/data.sqlite3",
            "databaseExists": true,
            "referenceCount": 7,
            "crdtReferenceCount": 4,
            "largestReferenceBytes": 1234,
        ]
        let bridge: NotesPrivate.Bridge = { _ in
            [
                "id": "note-1",
                "drawings": [
                    [
                        "attachmentIdentifier": "P1", "uti": "com.apple.paper", "kind": "paper",
                        "strokeCount": 0, "strokes": [Any](), "vectorDecode": "raster-fallback",
                        "decodePath": "ICAttachmentPaperBundleModel.generateFallbackPDFDataForAttachment",
                        "bestEffort": true, "pdfBase64": "JVBERi0xLjQK",
                    ] as [String: Any],
                    [
                        "attachmentIdentifier": "P2", "uti": "com.apple.paper", "kind": "paper",
                        "strokeCount": 0, "strokes": [Any](), "vectorDecode": "raster-fallback",
                        "decodePath": "legacy-pkdrawing-reference", "bestEffort": true,
                        "bundle": bundle,
                        "error":
                            "No vector strokes could be read for this Paper drawing, and its fallback image is not returned as SVG.",
                    ] as [String: Any],
                ] as [Any],
            ]
        }
        let result = try await NotesPrivate.run(
            tool: "notes_list_drawings",
            arguments: ["id": id],
            defaults: defaults,
            bridge: bridge
        )
        let entries = try XCTUnwrap(result["drawings"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 2)
        // The fallback PDF ride-along is preserved, never rendered as SVG.
        XCTAssertNil(entries[0]["svg"] as? String)
        XCTAssertNil(entries[0]["error"])
        XCTAssertEqual(entries[0]["pdfBase64"] as? String, "JVBERi0xLjQK")
        XCTAssertEqual(
            entries[0]["decodePath"] as? String,
            "ICAttachmentPaperBundleModel.generateFallbackPDFDataForAttachment"
        )
        // A legacy scan that found nothing keeps its bundle metadata and error.
        XCTAssertNil(entries[1]["svg"] as? String)
        XCTAssertNotNil(entries[1]["error"] as? String)
        XCTAssertEqual(entries[1]["decodePath"] as? String, "legacy-pkdrawing-reference")
        XCTAssertEqual((entries[1]["bundle"] as? [String: Any])?["crdtReferenceCount"] as? Int, 4)
        XCTAssertEqual(result["svg"] as? String, "")
        XCTAssertEqual(result["drawingCount"] as? Int, 2)
    }

    func testCreateMarkdownFromBlocksRendersAndRefusesConflicts() throws {
        let blocks: [Any] = [
            ["type": "title", "text": "Trip"],
            ["type": "body", "text": "Book"],
        ]
        let r = try request("notes_create_markdown", ["blocks": blocks])
        XCTAssertEqual(r.action, "create_markdown")
        XCTAssertEqual(r.args["markdown"] as? String, "# Trip\nBook")
        XCTAssertEqual(
            try request(
                "notes_create_markdown",
                [
                    "blocks": [["type": "body", "text": "Book"]] as [Any],
                    "title": "Trip",
                ]
            ).args["markdown"] as? String,
            "# Trip\n\nBook"
        )
        XCTAssertEqual(
            failure("notes_create_markdown", ["blocks": blocks, "markdown": "Book"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_create_markdown",
                ["blocks": [["type": "attachment", "file": "/tmp/x.png"]] as [Any]]
            )?.code,
            "invalid_blocks"
        )
        XCTAssertEqual(failure("notes_create_markdown", [:])?.code, "missing_markdown")
    }

    func testFolderGuardPassesThroughToTheBridgeActions() throws {
        let folder = "F00DF00D-1111-2222-3333-444455556666"
        XCTAssertEqual(
            try request(
                "notes_native_tags",
                [
                    "action": "add", "id": id, "tags": ["a"], "folder_identifier": folder,
                ]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            try request(
                "notes_checklist",
                [
                    "action": "set", "id": id, "done": true, "index": 0, "folderIdentifier": folder,
                ]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            try request(
                "notes_pin",
                [
                    "id": id, "pinned": true, "folder_identifier": folder,
                ]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            failure(
                "notes_pin",
                [
                    "id": id, "pinned": true, "folderIdentifier": folder, "folder_identifier": "other",
                ]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                [
                    "action": "list", "id": id, "folderIdentifier": folder,
                ]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            try request(
                "notes_table",
                ["action": "create", "id": id, "rows": [["a"]], "folder_identifier": folder]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            failure(
                "notes_table",
                ["action": "get", "id": id, "folderIdentifier": folder]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            try request(
                "notes_link",
                ["action": "insert_url", "id": id, "url": "https://example.com", "folder_identifier": folder]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            try request(
                "notes_link",
                ["action": "insert", "id": id, "target": other, "folderIdentifier": folder]
            ).args["folderIdentifier"] as? String,
            folder
        )
        XCTAssertEqual(
            failure(
                "notes_link",
                ["action": "list", "id": id, "folderIdentifier": folder]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertNil(
            try request("notes_native_tags", ["action": "add", "id": id, "tags": ["a"]])
                .args["folderIdentifier"] as? String
        )
    }

    func testReplacingTagsOnSeveralNotesNeedsAHashForEachOrNone() throws {
        let replace: [String: Any] = ["action": "replace", "ids": [id, other], "old": "a", "new": "b"]
        func with(_ key: String, _ value: Any) -> [String: Any] {
            replace.merging([key: value]) { $1 }
        }
        XCTAssertEqual(try request("notes_native_tags", replace).expectedHashes, [:])
        XCTAssertEqual(
            try request("notes_native_tags", with("expectedContentHashes", [id: "1", other: "2"])).expectedHashes,
            [id: "1", other: "2"]
        )
        XCTAssertEqual(
            failure("notes_native_tags", with("expectedContentHash", "1"))?.code,
            "invalid_arguments"
        )
        for hashes in [[id: "1"], [id: "1", other: "2", "8F3C2D10-1111-4222-8333-444455556666": "3"]] {
            XCTAssertEqual(
                failure("notes_native_tags", with("expectedContentHashes", hashes))?.code,
                "invalid_expectedContentHashes"
            )
        }
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                ["action": "add", "id": id, "tags": ["a"], "expectedContentHashes": [id: "1"]]
            )?.code,
            "invalid_arguments"
        )
    }

    /// Answers `getNote` with a note that holds `plain`, and records the notes it was asked for.
    private final class NoteRunner: NotesScriptRunning, @unchecked Sendable {
        var plain = "Plan"
        var read: [NSAppleScript.Subroutine] = []
        var log: (String) -> Void = { _ in }

        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            read.append(subroutine)
            log(subroutine.name)
            return ["n", "Plan", "f", "Work", "", "", plain, "", "false", "false", "0", "iCloud"]
        }
    }

    private func guardedAppend(hashOf text: String) async -> (log: [String], writes: [NotesPrivate.Request], Error?) {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        var log: [String] = []
        var writes: [NotesPrivate.Request] = []
        let runner = NoteRunner()
        runner.log = { log.append($0) }
        let scriptID = other
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_append_rich",
                arguments: [
                    "id": id, "content": "more", "expectedContentHash": NotesContentHash.hash(of: text),
                ],
                defaults: defaults,
                bridge: { request in
                    log.append(request.action)
                    if request.action == "revision" { return ["id": scriptID, "revision": "r1"] }
                    writes.append(request)
                    return ["verified": true]
                },
                runner: runner
            )
            // The note is read by the id that the bridge reports, which is the Notes app's.
            XCTAssertEqual(runner.read.first?.parameters, [.string(scriptID)])
            return (log, writes, nil)
        } catch { return (log, writes, error) }
    }

    func testAGuardedWriteTakesTheRevisionThenChecksTheHashThenHoldsTheWriteToIt() async throws {
        let (log, writes, error) = await guardedAppend(hashOf: "Plan")
        XCTAssertNil(error)
        // The revision comes first, so a change during the hash check still fails the write.
        XCTAssertEqual(log, ["revision", "getNote", "append"])
        XCTAssertEqual(writes.first?.args["expectedRevisions"] as? [String: String], [id: "r1"])
    }

    func testAChangedNoteNeverReachesTheWrite() async {
        let (log, writes, error) = await guardedAppend(hashOf: "before")
        XCTAssertEqual(error as? NotesWriteError, .stale)
        XCTAssertEqual(log, ["revision", "getNote"])
        XCTAssertTrue(writes.isEmpty)
    }

    // MARK: Tags

    func testTagCleaning() throws {
        XCTAssertEqual(try NotesPrivate.cleanTag("#work"), "work")
        XCTAssertEqual(try NotesPrivate.cleanTag("  ##a  "), "a")
        XCTAssertThrowsError(try NotesPrivate.cleanTag("two words"))
        XCTAssertThrowsError(try NotesPrivate.cleanTag("#"))
        XCTAssertThrowsError(try NotesPrivate.cleanTag(String(repeating: "x", count: 65)))
        XCTAssertThrowsError(try NotesPrivate.cleanTag(5))
    }

    func testTagAddDeduplicatesIgnoringCase() throws {
        let r = try request("notes_native_tags", ["action": "add", "id": id, "tags": ["#A", "a", "b"]])
        XCTAssertEqual(r.action, "tags.change")
        XCTAssertEqual(r.args["mode"] as? String, "add")
        XCTAssertEqual(r.args["tags"] as? [String], ["A", "b"])
    }

    func testTagListScopes() throws {
        XCTAssertEqual(try request("notes_native_tags", ["action": "list"]).args.count, 0)
        XCTAssertEqual(try request("notes_native_tags", ["action": "list", "id": id]).args["id"] as? String, id)
        let folder = try request(
            "notes_native_tags",
            ["action": "list", "folder": "Work/Clients", "account": "iCloud"]
        )
        XCTAssertEqual(folder.args["folder"] as? String, "Work/Clients")
        XCTAssertEqual(folder.args["account"] as? String, "iCloud")
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "list", "id": id, "folder": "x"])?.code,
            "conflicting_scope"
        )
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "list", "account": "iCloud"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(failure("notes_native_tags", ["action": "list", "tags": ["a"]])?.code, "invalid_arguments")
    }

    func testTagAddNeedsTagsAndOneNote() {
        XCTAssertEqual(failure("notes_native_tags", ["action": "add", "id": id])?.code, "missing_tags")
        XCTAssertEqual(failure("notes_native_tags", ["action": "add", "id": id, "tags": []])?.code, "invalid_tags")
        XCTAssertEqual(failure("notes_native_tags", ["action": "remove", "tags": ["a"]])?.code, "missing_id")
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "add", "id": id, "tags": ["a"], "ids": [other]])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(failure("notes_native_tags", ["action": "clear", "id": id])?.code, "invalid_action")
    }

    func testTagReplaceRequest() throws {
        let r = try request(
            "notes_native_tags",
            ["action": "replace", "ids": [id, other], "old": "#old", "new": "new"]
        )
        XCTAssertEqual(r.args["mode"] as? String, "replace")
        XCTAssertEqual(r.args["ids"] as? [String], [id, other])
        XCTAssertEqual(r.args["old"] as? String, "old")
        XCTAssertEqual(r.args["new"] as? String, "new")
        let single = try request("notes_native_tags", ["action": "replace", "id": id, "old": "a", "new": "b"])
        XCTAssertEqual(single.args["ids"] as? [String], [id])
        XCTAssertEqual(failure("notes_native_tags", ["action": "replace", "ids": [id]])?.code, "missing_tags")
        XCTAssertEqual(failure("notes_native_tags", ["action": "replace", "old": "a", "new": "b"])?.code, "missing_id")
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "replace", "ids": [], "old": "a", "new": "b"])?.code,
            "invalid_ids"
        )
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "replace", "ids": [id], "old": "a b", "new": "c"])?.code,
            "invalid_tags"
        )
    }

    // MARK: Checklist

    func testChecklistAdd() throws {
        let r = try request(
            "notes_checklist",
            ["action": "add", "id": id, "items": ["  Milk ", "Eggs"], "done": true]
        )
        XCTAssertEqual(r.action, "checklist.add")
        XCTAssertEqual(r.args["items"] as? [String], ["Milk", "Eggs"])
        XCTAssertEqual(r.args["done"] as? Bool, true)
        XCTAssertEqual(
            try request("notes_checklist", ["action": "add", "id": id, "items": ["a"]]).args["done"] as? Bool,
            false
        )
    }

    func testChecklistItemLimits() {
        XCTAssertEqual(failure("notes_checklist", ["action": "add", "id": id, "items": []])?.code, "invalid_items")
        XCTAssertEqual(
            failure("notes_checklist", ["action": "add", "id": id, "items": ["a\nb"]])?.code,
            "invalid_items"
        )
        XCTAssertEqual(failure("notes_checklist", ["action": "add", "id": id, "items": ["  "]])?.code, "invalid_items")
        XCTAssertEqual(
            failure("notes_checklist", ["action": "add", "id": id, "items": Array(repeating: "x", count: 129)])?.code,
            "invalid_items"
        )
        XCTAssertEqual(
            failure("notes_checklist", ["action": "add", "id": id, "items": [String(repeating: "x", count: 1001)]])?
                .code,
            "invalid_items"
        )
        XCTAssertNil(
            failure("notes_checklist", ["action": "add", "id": id, "items": Array(repeating: "x", count: 128)])
        )
    }

    func testChecklistSet() throws {
        let byIndex = try request("notes_checklist", ["action": "set", "id": id, "index": 2, "done": true])
        XCTAssertEqual(byIndex.action, "checklist.set")
        XCTAssertEqual(byIndex.args["index"] as? Int, 2)
        XCTAssertEqual(byIndex.args["done"] as? Bool, true)
        let byText = try request("notes_checklist", ["action": "set", "id": id, "text": "Milk", "done": false])
        XCTAssertEqual(byText.args["text"] as? String, "Milk")
        XCTAssertEqual(failure("notes_checklist", ["action": "set", "id": id, "done": true])?.code, "missing_item")
        XCTAssertEqual(failure("notes_checklist", ["action": "set", "id": id, "index": 1])?.code, "missing_done")
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "index": 1, "text": "a", "done": true])?.code,
            "conflicting_item"
        )
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "index": -1, "done": true])?.code,
            "invalid_index"
        )
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "index": 1.5, "done": true])?.code,
            "invalid_index"
        )
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "items": ["a"], "done": true])?.code,
            "invalid_arguments"
        )
    }

    func testChecklistGetTakesOnlyId() throws {
        XCTAssertEqual(try request("notes_checklist", ["action": "get", "id": id]).action, "checklist.get")
        XCTAssertEqual(
            failure("notes_checklist", ["action": "get", "id": id, "done": true])?.code,
            "invalid_arguments"
        )
    }

    // MARK: Tables

    func testTableRows() throws {
        let r = try request("notes_table", ["action": "create", "id": id, "rows": [["a", "b"], ["c", ""]]])
        XCTAssertEqual(r.action, "table.create")
        XCTAssertEqual(r.args["rows"] as? [[String]], [["a", "b"], ["c", ""]])
    }

    func testTableRowValidation() {
        func code(_ rows: Any) -> String? {
            failure("notes_table", ["action": "create", "id": id, "rows": rows])?.code
        }
        XCTAssertEqual(code([]), "invalid_rows")
        XCTAssertEqual(code([[]]), "invalid_rows")
        XCTAssertEqual(code([["a"], ["b", "c"]]), "invalid_rows")
        XCTAssertEqual(code([["a\tb"]]), "invalid_rows")
        XCTAssertEqual(code([["a\nb"]]), "invalid_rows")
        XCTAssertEqual(code([[1]]), "invalid_rows")
        XCTAssertEqual(code([Array(repeating: "x", count: 101)]), "invalid_rows")
        XCTAssertEqual(code(Array(repeating: ["x"], count: 1001)), "invalid_rows")
        XCTAssertNil(code(Array(repeating: ["x"], count: 1000)))
        XCTAssertEqual(failure("notes_table", ["action": "create", "id": id])?.code, "invalid_rows")
        XCTAssertEqual(failure("notes_table", ["action": "get", "id": id, "rows": [["a"]]])?.code, "invalid_arguments")
    }

    func testTableEditsBecomeNotesEditObjectEdits() throws {
        let append = try request(
            "notes_table",
            ["action": "append_rows", "id": id, "rows": [["a", "b"]], "expectedContentHash": "h"]
        )
        XCTAssertEqual(append.action, "table.edit")
        XCTAssertEqual(append.args["expectedContentHash"] as? String, "h")
        let edit = try XCTUnwrap((append.args["edits"] as? [[String: Any]])?.first)
        XCTAssertEqual(edit["op"] as? String, "insert_rows")
        XCTAssertEqual(edit["table"] as? Int, 0)
        XCTAssertNil(edit["at"])
        XCTAssertEqual(
            try NotesEdit.parse(append.args).objectEdit,
            .insertRows(table: .index(0), rows: [["a", "b"]], at: nil)
        )

        let insert = try request(
            "notes_table",
            ["action": "insert_rows", "id": id, "table": 1, "rows": [["x"]], "at": 0, "expectedContentHash": "h"]
        )
        XCTAssertEqual(
            try NotesEdit.parse(insert.args).objectEdit,
            .insertRows(table: .index(1), rows: [["x"]], at: 0)
        )
        let cell = try request(
            "notes_table",
            ["action": "set_cell", "id": id, "row": 2, "column": 1, "text": "done", "expectedContentHash": "h"]
        )
        XCTAssertEqual(
            try NotesEdit.parse(cell.args).objectEdit,
            .setCell(table: .index(0), row: 2, column: 1, text: "done")
        )

        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "append_rows"]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "append_rows", "dryRun": true]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "get"]))
    }

    func testTableEditsTakeTheNumbersAnMCPCallSends() throws {
        let call: [String: Value] = [
            "action": .string("insert_rows"), "id": .string(id), "rows": .array([.array([.string("x")])]),
            "at": .int(1), "table": .int(0), "expectedContentHash": .string("h"),
        ]
        let insert = try request("notes_table", try NotesPrivateArguments.plain(call))
        XCTAssertEqual(
            try NotesEdit.parse(insert.args).objectEdit,
            .insertRows(table: .index(0), rows: [["x"]], at: 1)
        )
    }

    func testTableEditsAreRefusedBeforeTheBridge() {
        XCTAssertEqual(
            failure("notes_table", ["action": "append_rows", "id": id, "rows": [["a"]]])?.code,
            "missing_expectedContentHash"
        )
        XCTAssertEqual(
            failure("notes_table", ["action": "insert_rows", "id": id, "rows": [["a"]], "expectedContentHash": "h"])?
                .code,
            "missing_at"
        )
        XCTAssertEqual(
            failure(
                "notes_table",
                ["action": "append_rows", "id": id, "rows": [["a\nb"]], "expectedContentHash": "h"]
            )?
            .code,
            "invalid_rows"
        )
        XCTAssertEqual(
            failure("notes_table", ["action": "set_cell", "id": id, "rows": [["a"]], "expectedContentHash": "h"])?.code,
            "unknown_property"
        )
        XCTAssertEqual(
            failure("notes_table", ["action": "create", "id": id, "rows": [["a"]], "at": 0])?.code,
            "unknown_property"
        )
    }

    // MARK: Links

    func testLinkRequests() throws {
        XCTAssertEqual(try request("notes_link", ["action": "get", "id": id]).action, "link.get")
        XCTAssertEqual(try request("notes_link", ["action": "list", "id": id]).action, "link.list")
        let insert = try request("notes_link", ["action": "insert", "id": id, "target": other, "label": "See this"])
        XCTAssertEqual(insert.action, "link.insert")
        XCTAssertEqual(insert.args["target"] as? String, other)
        XCTAssertEqual(insert.args["label"] as? String, "See this")
        XCTAssertEqual(failure("notes_link", ["action": "insert", "id": id])?.code, "missing_target")
        XCTAssertEqual(failure("notes_link", ["action": "get", "id": id, "target": other])?.code, "invalid_arguments")
        XCTAssertEqual(
            failure("notes_link", ["action": "insert", "id": id, "target": other, "label": "a\nb"])?.code,
            "invalid_label"
        )
    }

    // MARK: Append and Markdown

    func testAppendKeepsContentUntrimmed() throws {
        func append(_ content: String, format: String? = nil) throws -> NotesPrivate.Request {
            var arguments = ["id": id, "content": content, "expectedContentHash": "a"]
            arguments["format"] = format
            return try request("notes_append_rich", arguments)
        }
        let r = try append("  line one\nline two\n", format: "markdown")
        XCTAssertEqual(r.action, "append")
        XCTAssertEqual(r.args["content"] as? String, "  line one\nline two\n")
        XCTAssertEqual(r.args["format"] as? String, "markdown")
        XCTAssertEqual(try append("x").args["format"] as? String, "plaintext")
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "format": "html"])?.code,
            "invalid_format"
        )
        XCTAssertEqual(failure("notes_append_rich", ["id": id, "content": " \n "])?.code, "missing_content")
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": String(repeating: "x", count: 200_001)])?.code,
            "invalid_content"
        )
    }

    func testAppendFromBlocksRendersMarkdownAndRefusesConflicts() throws {
        let blocks: [Any] = [
            ["type": "heading", "text": "Next"],
            ["type": "body", "runs": [["text": "Book", "bold": true]] as [Any]],
        ]
        let r = try request("notes_append_rich", ["id": id, "blocks": blocks, "expectedContentHash": "h"])
        XCTAssertEqual(r.action, "append")
        XCTAssertEqual(r.args["content"] as? String, "## Next\n**Book**")
        XCTAssertEqual(r.args["format"] as? String, "markdown")
        XCTAssertEqual(r.args["position"] as? String, "end")
        XCTAssertEqual(r.expectedHashes, [id: "h"])
        XCTAssertEqual(
            try request(
                "notes_append_rich",
                ["id": id, "blocks": blocks, "format": "markdown", "expectedContentHash": "h"]
            )
            .args["format"] as? String,
            "markdown"
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                ["id": id, "blocks": blocks, "format": "plaintext", "expectedContentHash": "h"]
            )?.code,
            "invalid_format"
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "blocks": blocks, "content": "x", "expectedContentHash": "h"])?
                .code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                [
                    "id": id, "blocks": [["type": "attachment", "file": "/tmp/x.png"]] as [Any],
                    "expectedContentHash": "h",
                ]
            )?.code,
            "invalid_blocks"
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "blocks": [Any](), "expectedContentHash": "h"])?.code,
            "invalid_blocks"
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                ["id": id, "blocks": [["type": "title", "text": "T"]] as [Any], "expectedContentHash": "h"]
            )?.code,
            "invalid_blocks"
        )
        // The engine's note spellings name the same note.
        XCTAssertEqual(
            try request("notes_append_rich", ["note_uuid": id, "content": "x", "expectedContentHash": "h"])
                .args["id"] as? String,
            id
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "note_id": other, "content": "x", "expectedContentHash": "h"])?
                .code,
            "invalid_arguments"
        )
    }

    func testAppendPositionSpellings() throws {
        func position(_ value: String?) throws -> String? {
            var arguments: [String: Any] = ["id": id, "content": "x", "expectedContentHash": "h"]
            arguments["position"] = value
            return try request("notes_append_rich", arguments).args["position"] as? String
        }
        XCTAssertEqual(try position(nil), "end")
        XCTAssertEqual(try position("end"), "end")
        XCTAssertEqual(try position("append"), "end")
        XCTAssertEqual(try position("start"), "start")
        XCTAssertEqual(try position("prepend"), "start")
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "position": "middle", "expectedContentHash": "h"])?
                .code,
            "invalid_position"
        )
    }

    func testAppendPreserveAttachmentsTakesTextBlocksOnly() throws {
        let folder = "F00DF00D-1111-2222-3333-444455556666"
        let base: [String: Any] = [
            "id": id, "expectedContentHash": "h", "folder_identifier": folder,
            "blocks": [["type": "body", "text": "Note"]] as [Any],
        ]
        let r = try request("notes_append_rich", base.merging(["preserveAttachments": true]) { _, new in new })
        XCTAssertEqual(r.args["preserveAttachments"] as? Bool, true)
        XCTAssertEqual(r.args["folderIdentifier"] as? String, folder)
        XCTAssertNil(r.args["preserve_attachments"])
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                base.merging(["preserveAttachments": true, "preserve_attachments": false]) { _, new in new }
            )?.code,
            "invalid_arguments"
        )
        func refusing(_ block: [String: Any]) -> String? {
            failure(
                "notes_append_rich",
                ["id": id, "expectedContentHash": "h", "preserve_attachments": true, "blocks": [block] as [Any]]
            )?.code
        }
        XCTAssertEqual(refusing(["type": "divider"]), "invalid_blocks")
        XCTAssertEqual(refusing(["type": "table", "rows": [["a"]]]), "invalid_blocks")
        XCTAssertEqual(refusing(["type": "link", "url": "https://example.com"]), "invalid_blocks")
        XCTAssertEqual(
            refusing(["type": "body", "runs": [["noteLink": "ABC12345-1234-1234-1234-1234567890AB"]] as [Any]]),
            "invalid_blocks"
        )
        let hyperlink: [String: Any] = [
            "type": "link", "url": "https://example.com", "mode": "hyperlink", "text": "Example",
        ]
        XCTAssertNotNil(
            try request(
                "notes_append_rich",
                ["id": id, "expectedContentHash": "h", "preserve_attachments": true, "blocks": [hyperlink] as [Any]]
            )
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                [
                    "id": id, "content": "x", "expectedContentHash": "h", "folderIdentifier": folder,
                    "folder_identifier": "other",
                ]
            )?.code,
            "invalid_arguments"
        )
    }

    func testAppendDryRunAndRevisionBeforeBuilders() throws {
        let scriptID = "x-coredata://STORE/ICNote/p9"
        let token = encodeMoveRevision(MoveRevision(note: scriptID, folder: "f", hash: "abc123"))
        let preview = try request("notes_append_rich", ["id": id, "content": "x", "dryRun": true])
        XCTAssertEqual(preview.args["dryRun"] as? Bool, true)
        XCTAssertEqual(preview.expectedHashes, [:])
        XCTAssertNil(preview.args["revisionBefore"])
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_append_rich", arguments: ["id": id, "dryRun": true]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_append_rich", arguments: ["id": id, "dry_run": true]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_append_rich", arguments: ["id": id, "content": "x"]))
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "dryRun": true, "expectedContentHash": "h"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "dryRun": true, "revisionBefore": token])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "dryRun": true, "dry_run": false])?.code,
            "invalid_arguments"
        )
        for spelling in ["revisionBefore", "revision_before"] {
            let applied = try request("notes_append_rich", ["id": id, "content": "x", spelling: token])
            XCTAssertEqual(applied.expectedHashes, [id: "abc123"], spelling)
            XCTAssertNil(applied.args["revisionBefore"], spelling)
            XCTAssertNil(applied.args["expectedContentHash"], spelling)
        }
        XCTAssertEqual(
            try request(
                "notes_append_rich",
                ["id": id, "content": "x", "revisionBefore": token, "expectedContentHash": "abc123"]
            )
            .expectedHashes,
            [id: "abc123"]
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                ["id": id, "content": "x", "revisionBefore": token, "expectedContentHash": "no"]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_append_rich",
                ["id": id, "content": "x", "revisionBefore": token, "revision_before": token + "x"]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "revisionBefore": "not-a-token"])?.code,
            "invalid_revisionBefore"
        )
        // A token in the engine's combined attachment-preserving form is not one this dry run issued.
        XCTAssertEqual(
            failure("notes_append_rich", ["id": id, "content": "x", "revisionBefore": "attachments-v1:abc|def"])?.code,
            "invalid_revisionBefore"
        )
        XCTAssertThrowsError(try decodeMoveRevision("not-a-token", what: "append")) { error in
            XCTAssertTrue(
                (error as? MoveRevisionError)?.message.contains("not a token from a dry-run append") ?? false
            )
        }
    }

    /// Records a bridge's calls and answers `revision` for the note the runner reads.
    private final class AppendProbe: @unchecked Sendable {
        var log: [String] = []
        var writes: [NotesPrivate.Request] = []

        func bridge(scriptID: String) -> NotesPrivate.Bridge {
            { request in
                self.log.append(request.action)
                if request.action == "revision" {
                    return [
                        "id": scriptID, "revision": "r1", "pinned": false,
                        "folderIdentifier": "F00DF00D-1111-2222-3333-444455556666",
                        "folderId": "x-coredata://STORE/ICFolder/p2",
                    ]
                }
                self.writes.append(request)
                return ["verified": true]
            }
        }
    }

    /// Answers the bridge reads a guarded preview makes (revision, structure,
    /// paragraph list, checklist get) from per-note fixtures, records writing
    /// calls (a bridge call carrying `dryRun` is not one), and can fail a
    /// bridge dry run (the glyph-paragraph arbitration) with `dryLinkError`.
    private final class PreviewProbe: @unchecked Sendable {
        var log: [String] = []
        var writes: [NotesPrivate.Request] = []
        var scriptIDByIdent: [String: String] = [:]
        var folderByScriptID: [String: String] = [:]
        var blocksByIdent: [String: [[String: Any]]] = [:]
        var paragraphsByIdent: [String: [[String: Any]]] = [:]
        var checklistTexts: [String] = []
        var missingIdents: Set<String> = []
        var dryLinkError: NotesPrivate.Failure?

        func bridge() -> NotesPrivate.Bridge {
            { request in
                self.log.append(request.action)
                let ident = request.args["id"] as? String ?? ""
                switch request.action {
                case "revision":
                    if self.missingIdents.contains(ident) {
                        throw NotesPrivate.Failure(code: "note_not_found", message: "No such note.")
                    }
                    let scriptID = self.scriptIDByIdent[ident] ?? ident
                    return [
                        "id": scriptID, "revision": "r1", "pinned": false,
                        "folderIdentifier": self.folderByScriptID[scriptID] ?? "FOLDER-UUID",
                        "folderId": "x-coredata://STORE/ICFolder/p2",
                    ]
                case "structure":
                    return ["id": ident, "blocks": self.blocksByIdent[ident] ?? []]
                case "paragraph.list":
                    return ["id": ident, "paragraphs": self.paragraphsByIdent[ident] ?? []]
                case "checklist.get":
                    let items: [[String: Any]] = self.checklistTexts.enumerated().map { index, text in
                        ["index": index, "text": text, "done": false]
                    }
                    return ["id": ident, "items": items, "total": items.count]
                case "link.insert", "link.url", "link.section":
                    if request.args["dryRun"] as? Bool == true {
                        if let error = self.dryLinkError { throw error }
                        return ["dryRun": true]
                    }
                    self.writes.append(request)
                    return ["verified": true]
                default:
                    self.writes.append(request)
                    return ["verified": true]
                }
            }
        }
    }

    private func previewBlock(
        _ text: String,
        style: String = "body",
        styleType: Int = 3,
        objects: [String]? = nil
    ) -> [String: Any] {
        var block: [String: Any] = ["text": text, "style": style, "styleType": styleType]
        if let objects { block["objects"] = objects }
        return block
    }

    func testAppendDryRunMintsTheTokenAndWritesNothing() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        runner.log = { probe.log.append($0) }
        let result = try await NotesPrivate.run(
            tool: "notes_append_rich",
            arguments: [
                "note_uuid": id, "position": "prepend", "dry_run": true,
                "blocks": [["type": "body", "text": "First"]] as [Any],
            ],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(result["dryRun"] as? Bool, true)
        XCTAssertNil(result["verified"])
        XCTAssertEqual(result["position"] as? String, "start")
        XCTAssertEqual(result["folderIdentifier"] as? String, "F00DF00D-1111-2222-3333-444455556666")
        let token = try XCTUnwrap(result["revisionBefore"] as? String)
        XCTAssertEqual(
            try decodeMoveRevision(token, what: "append"),
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        XCTAssertEqual(probe.log, ["revision", "getNote"])
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testAppendDryRunRefusesANoteInAnotherFolder() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        let probe = AppendProbe()
        let runner = NoteRunner()
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_append_rich",
                arguments: ["id": id, "content": "x", "dryRun": true, "folder_identifier": "nope"],
                defaults: defaults,
                bridge: probe.bridge(scriptID: other),
                runner: runner
            )
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "folder_changed")
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testAppendWithRevisionBeforeIsHeldToTheTokenHash() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        runner.log = { probe.log.append($0) }
        let token = encodeMoveRevision(
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        let folder = "F00DF00D-1111-2222-3333-444455556666"
        _ = try await NotesPrivate.run(
            tool: "notes_append_rich",
            arguments: [
                "id": id, "position": "prepend", "revision_before": token, "folder_identifier": folder,
                "blocks": [["type": "body", "text": "First"]] as [Any],
            ],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(probe.log, ["revision", "getNote", "revision", "getNote", "append"])
        XCTAssertEqual(probe.writes.count, 1)
        XCTAssertEqual(probe.writes.first?.args["position"] as? String, "start")
        XCTAssertEqual(probe.writes.first?.args["folderIdentifier"] as? String, folder)
        XCTAssertEqual(probe.writes.first?.args["format"] as? String, "markdown")
        XCTAssertEqual(probe.writes.first?.args["content"] as? String, "First")
        XCTAssertEqual(probe.writes.first?.args["expectedRevisions"] as? [String: String], [id: "r1"])
    }

    func testAppendRevisionBeforeRefusesAnotherNoteFolderOrText() async {
        let tokenHash = NotesContentHash.hash(of: "Plan")
        let cases: [(MoveRevision, String, String?)] = [
            // A token issued for a different note.
            (
                MoveRevision(note: "x-coredata://STORE/ICNote/p999", folder: "f", hash: tokenHash),
                "invalid_arguments", "different note"
            ),
            // A token issued while the note was in another folder.
            (MoveRevision(note: other, folder: "elsewhere", hash: tokenHash), "folder_changed", nil),
        ]
        for (revision, code, message) in cases {
            let defaults = suite()
            defaults.set(true, forKey: NotesPrivate.settingKey)
            NotesWriteTools.setWritesEnabled(true, in: defaults)
            let probe = AppendProbe()
            let runner = NoteRunner()
            do {
                _ = try await NotesPrivate.run(
                    tool: "notes_append_rich",
                    arguments: ["id": id, "content": "x", "revisionBefore": encodeMoveRevision(revision)],
                    defaults: defaults,
                    bridge: probe.bridge(scriptID: other),
                    runner: runner
                )
                XCTFail("expected a refusal")
            } catch let error as NotesPrivate.Failure {
                XCTAssertEqual(error.code, code)
                if let message { XCTAssertTrue(error.message.contains(message)) }
            } catch { XCTFail("\(error)") }
            XCTAssertTrue(probe.writes.isEmpty)
        }
        // The note's text changed since the preview: the hash check refuses before any write.
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        runner.plain = "Changed"
        let token = encodeMoveRevision(MoveRevision(note: other, folder: "f", hash: tokenHash))
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_append_rich",
                arguments: ["id": id, "content": "x", "revisionBefore": token],
                defaults: defaults,
                bridge: probe.bridge(scriptID: other),
                runner: runner
            )
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? NotesWriteError, .stale)
        }
        XCTAssertTrue(probe.writes.isEmpty)
    }

    // MARK: Guarded changes (dryRun / revisionBefore) and checklist replace

    /// A pin token as a pin dry run mints it: the move revision fields plus the pinned state.
    private func pinToken(pinned: Bool, hash: String = "abc123") -> String {
        let object: [String: String] = [
            "v": "1", "note": other, "folder": "f", "hash": hash, "pinned": pinned ? "true" : "false",
        ]
        return ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
            .base64EncodedString()
    }

    func testGuardedChangeDryRunAndRevisionBeforeBuilders() throws {
        let token = encodeMoveRevision(MoveRevision(note: other, folder: "f", hash: "abc123"))
        // Tags: add and remove take the two-step; list and the multi-note replace do not.
        let tagDry = try request("notes_native_tags", ["action": "add", "id": id, "tags": ["a"], "dry_run": true])
        XCTAssertEqual(tagDry.args["dryRun"] as? Bool, true)
        XCTAssertEqual(tagDry.expectedHashes, [:])
        XCTAssertFalse(
            NotesPrivate.isWrite(tool: "notes_native_tags", arguments: ["action": "add", "id": id, "dryRun": true])
        )
        XCTAssertEqual(
            try request("notes_native_tags", ["action": "remove", "id": id, "tags": ["a"], "revisionBefore": token])
                .expectedHashes,
            [id: "abc123"]
        )
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                ["action": "add", "id": id, "tags": ["a"], "dryRun": true, "expectedContentHash": "h"]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                ["action": "add", "id": id, "tags": ["a"], "dryRun": true, "revision_before": token]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "add", "id": id, "tags": ["a"], "revisionBefore": "nope"])?.code,
            "invalid_revisionBefore"
        )
        XCTAssertEqual(
            failure("notes_native_tags", ["action": "list", "id": id, "dryRun": true])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                ["action": "replace", "ids": [id], "old": "a", "new": "b", "revisionBefore": token] as [String: Any]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_native_tags",
                ["action": "replace", "ids": [id], "old": "a", "new": "b", "dryRun": true] as [String: Any]
            )?.code,
            "invalid_arguments"
        )

        // Checklist: add and set take it; get does not.
        let listDry = try request("notes_checklist", ["action": "add", "id": id, "items": ["a"], "dryRun": true])
        XCTAssertEqual(listDry.args["dryRun"] as? Bool, true)
        XCTAssertFalse(
            NotesPrivate.isWrite(tool: "notes_checklist", arguments: ["action": "add", "id": id, "dry_run": true])
        )
        XCTAssertEqual(
            try request(
                "notes_checklist",
                ["action": "set", "id": id, "index": 0, "done": true, "revision_before": token]
            )
            .expectedHashes,
            [id: "abc123"]
        )
        XCTAssertEqual(
            failure("notes_checklist", ["action": "get", "id": id, "dryRun": true])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_checklist",
                [
                    "action": "set", "id": id, "index": 0, "done": true, "revisionBefore": token,
                    "expectedContentHash": "no",
                ]
            )?.code,
            "invalid_arguments"
        )

        // Table create takes it; get does not. The edits take it through notes_edit.
        let tableDry = try request("notes_table", ["action": "create", "id": id, "rows": [["a"]], "dry_run": true])
        XCTAssertEqual(tableDry.action, "table.create")
        XCTAssertEqual(tableDry.args["dryRun"] as? Bool, true)
        XCTAssertFalse(
            NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "create", "id": id, "dryRun": true])
        )
        XCTAssertEqual(
            try request("notes_table", ["action": "create", "id": id, "rows": [["a"]], "revisionBefore": token])
                .expectedHashes,
            [id: "abc123"]
        )
        XCTAssertEqual(
            failure("notes_table", ["action": "get", "id": id, "dryRun": true])?.code,
            "invalid_arguments"
        )
        let editToken = try request(
            "notes_table",
            ["action": "append_rows", "id": id, "rows": [["a"]], "revisionBefore": token, "folderIdentifier": "FOLDER"]
        )
        XCTAssertEqual(editToken.args["revisionBefore"] as? String, token)
        let editParsed = try NotesEdit.parse(editToken.args)
        XCTAssertEqual(editParsed.revision?.hash, "abc123")
        XCTAssertEqual(editParsed.folderIdentifier, "FOLDER")
        XCTAssertFalse(
            NotesPrivate.isWrite(tool: "notes_table", arguments: ["action": "append_rows", "dry_run": true])
        )

        // Links: insert, insert_url, and insert_section take it; get and list do not.
        XCTAssertFalse(
            NotesPrivate.isWrite(
                tool: "notes_link",
                arguments: ["action": "insert", "id": id, "target": other, "dryRun": true]
            )
        )
        XCTAssertEqual(
            try request("notes_link", ["action": "insert", "id": id, "target": other, "revisionBefore": token])
                .expectedHashes,
            [id: "abc123"]
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "get", "id": id, "dryRun": true])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_link",
                ["action": "insert", "id": id, "target": other, "dryRun": true, "expectedContentHash": "h"]
            )?.code,
            "invalid_arguments"
        )
    }

    func testChecklistReplaceBuilder() throws {
        let replaced = try request(
            "notes_checklist",
            ["action": "add", "id": id, "items": ["a", "b"], "replace": true]
        )
        XCTAssertEqual(replaced.action, "checklist.add")
        XCTAssertEqual(replaced.args["replace"] as? Bool, true)
        let appended = try request("notes_checklist", ["action": "add", "id": id, "items": ["a"]])
        XCTAssertNil(appended.args["replace"])
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "index": 0, "done": true, "replace": true])?.code,
            "invalid_arguments"
        )
    }

    func testLinkAfterMatchAndSectionBuilders() throws {
        let inserted = try request(
            "notes_link",
            ["action": "insert", "id": id, "target": other, "afterMatch": "Intro paragraph"]
        )
        XCTAssertEqual(inserted.action, "link.insert")
        XCTAssertEqual(inserted.args["afterMatch"] as? String, "Intro paragraph")

        let plain = try request(
            "notes_link",
            ["action": "insert_url", "id": id, "url": "https://example.com", "card": false, "afterMatch": "Intro"]
        )
        XCTAssertEqual(plain.action, "link.url")
        XCTAssertEqual(plain.args["afterMatch"] as? String, "Intro")
        // A card goes at the end; afterMatch needs a plain link.
        XCTAssertEqual(
            failure(
                "notes_link",
                ["action": "insert_url", "id": id, "url": "https://example.com", "afterMatch": "Intro"]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_link",
                ["action": "insert_url", "id": id, "url": "https://example.com", "card": true, "afterMatch": "Intro"]
            )?.code,
            "invalid_arguments"
        )

        // Section links: the target defaults to this note, and neither heading nor paragraphId
        // names its first heading.
        let section = try request("notes_link", ["action": "insert_section", "id": id])
        XCTAssertEqual(section.action, "link.section")
        XCTAssertEqual(section.args["position"] as? String, "end")
        XCTAssertNil(section.args["target"])
        XCTAssertNil(section.args["heading"])

        let headed = try request(
            "notes_link",
            [
                "action": "insert_section", "id": id, "target": other, "heading": "Work",
                "position": "below_title", "clearExistingSectionLinks": true,
                "targetFolderIdentifier": "FOLDER", "dryRun": true,
            ]
        )
        XCTAssertEqual(headed.args["target"] as? String, other)
        XCTAssertEqual(headed.args["heading"] as? String, "Work")
        XCTAssertEqual(headed.args["position"] as? String, "belowTitle")
        XCTAssertEqual(headed.args["clearExistingSectionLinks"] as? Bool, true)
        XCTAssertEqual(headed.args["targetFolderIdentifier"] as? String, "FOLDER")
        XCTAssertEqual(headed.args["dryRun"] as? Bool, true)
        XCTAssertFalse(
            NotesPrivate.isWrite(tool: "notes_link", arguments: ["action": "insert_section", "id": id, "dryRun": true])
        )

        let byParagraph = try request(
            "notes_link",
            ["action": "insert_section", "id": id, "paragraphId": "11111111-2222-3333-4444-555555555555"]
        )
        XCTAssertEqual(byParagraph.args["paragraphId"] as? String, "11111111-2222-3333-4444-555555555555")

        XCTAssertEqual(
            failure(
                "notes_link",
                [
                    "action": "insert_section", "id": id, "heading": "Work",
                    "paragraphId": "11111111-2222-3333-4444-555555555555",
                ]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_section", "id": id, "paragraphId": "nope"])?.code,
            "invalid_paragraphId"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_section", "id": id, "position": "start"])?.code,
            "invalid_position"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_section", "id": id, "targetFolderIdentifier": "FOLDER"])?.code,
            "invalid_arguments"
        )
        // Two UUIDs name two notes the builder can tell apart: the other note's folder is required.
        XCTAssertEqual(
            failure(
                "notes_link",
                [
                    "action": "insert_section", "id": "11111111-2222-3333-4444-555555555555",
                    "target": "22222222-3333-4444-5555-666666666666",
                ]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertNotNil(
            try? request(
                "notes_link",
                [
                    "action": "insert_section", "id": "11111111-2222-3333-4444-555555555555",
                    "target": "22222222-3333-4444-5555-666666666666", "targetFolderIdentifier": "FOLDER",
                ]
            )
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_section", "id": id, "url": "https://example.com"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_section", "id": id, "afterMatch": "Intro"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert", "id": id, "target": other, "heading": "Work"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_url", "id": id, "url": "https://example.com", "position": "end"])?
                .code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "get", "id": id, "afterMatch": "Intro"])?.code,
            "invalid_arguments"
        )
    }

    func testPinRevisionBeforeBuilders() throws {
        let dry = try request("notes_pin", ["id": id, "pinned": true, "dryRun": true])
        XCTAssertEqual(dry.args["dryRun"] as? Bool, true)
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_pin", arguments: ["id": id, "pinned": true, "dry_run": true]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_pin", arguments: ["id": id, "pinned": true]))

        let hashed = try request("notes_pin", ["id": id, "pinned": true, "expectedContentHash": "h"])
        XCTAssertEqual(hashed.expectedHashes, [id: "h"])
        XCTAssertNil(hashed.args["expectedPinned"])

        // A plain move token bounds the text and folder; a pin token also bounds the pinned
        // state, which the apply derives as its expectedPinned.
        let plain = encodeMoveRevision(MoveRevision(note: other, folder: "f", hash: "abc123"))
        let plainPin = try request("notes_pin", ["id": id, "pinned": true, "revisionBefore": plain])
        XCTAssertEqual(plainPin.expectedHashes, [id: "abc123"])
        XCTAssertNil(plainPin.args["expectedPinned"])

        let bound = try request("notes_pin", ["id": id, "pinned": true, "revisionBefore": pinToken(pinned: false)])
        XCTAssertEqual(bound.expectedHashes, [id: "abc123"])
        XCTAssertEqual(bound.args["expectedPinned"] as? Bool, false)
        let agreeing = try request(
            "notes_pin",
            ["id": id, "pinned": true, "revisionBefore": pinToken(pinned: true), "expected_pinned": true]
        )
        XCTAssertEqual(agreeing.args["expectedPinned"] as? Bool, true)
        XCTAssertEqual(
            failure(
                "notes_pin",
                ["id": id, "pinned": true, "revisionBefore": pinToken(pinned: true), "expected_pinned": false]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_pin", ["id": id, "pinned": true, "dryRun": true, "revisionBefore": plain])?.code,
            "invalid_arguments"
        )
    }

    func testChecklistDryRunMintsTheTokenAndWritesNothing() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        runner.log = { probe.log.append($0) }
        let result = try await NotesPrivate.run(
            tool: "notes_checklist",
            arguments: ["id": id, "action": "add", "items": ["one"], "replace": true, "dry_run": true],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(result["dryRun"] as? Bool, true)
        XCTAssertEqual(result["title"] as? String, "Plan")
        XCTAssertEqual(result["items"] as? [String], ["one"])
        XCTAssertEqual(result["replace"] as? Bool, true)
        let token = try XCTUnwrap(result["revisionBefore"] as? String)
        XCTAssertEqual(
            try decodeMoveRevision(token, what: "checklist change"),
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        XCTAssertEqual(probe.log, ["revision", "getNote"])
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testChecklistWithRevisionBeforeIsHeldToTheToken() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        runner.log = { probe.log.append($0) }
        let token = encodeMoveRevision(
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        _ = try await NotesPrivate.run(
            tool: "notes_checklist",
            arguments: ["id": id, "action": "add", "items": ["one"], "replace": true, "revisionBefore": token],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(probe.log, ["revision", "getNote", "revision", "getNote", "checklist.add"])
        XCTAssertEqual(probe.writes.first?.args["replace"] as? Bool, true)
        XCTAssertEqual(probe.writes.first?.args["expectedRevisions"] as? [String: String], [id: "r1"])
    }

    func testChecklistRevisionBeforeRefusesAnotherFolder() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        let token = encodeMoveRevision(
            MoveRevision(note: other, folder: "elsewhere", hash: NotesContentHash.hash(of: "Plan"))
        )
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_checklist",
                arguments: ["id": id, "action": "set", "index": 0, "done": true, "revisionBefore": token],
                defaults: defaults,
                bridge: probe.bridge(scriptID: other),
                runner: runner
            )
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "folder_changed")
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testPinDryRunTokenCarriesThePinnedState() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        let probe = AppendProbe()
        let runner = NoteRunner()
        let preview = try await NotesPrivate.run(
            tool: "notes_pin",
            arguments: ["id": id, "pinned": true, "dryRun": true],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(preview["dryRun"] as? Bool, true)
        XCTAssertEqual(preview["currentlyPinned"] as? Bool, false)
        XCTAssertEqual(preview["pinned"] as? Bool, true)
        let token = try XCTUnwrap(preview["revisionBefore"] as? String)
        XCTAssertEqual(
            try decodeMoveRevision(token, what: "pin"),
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        // The token the bridge read backs also carries the pinned state.
        let data = try XCTUnwrap(Data(base64Encoded: token))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["pinned"] as? String, "false")
        XCTAssertTrue(probe.writes.isEmpty)

        // Passing it back derives expectedPinned for the bridge, beside the held revision.
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        _ = try await NotesPrivate.run(
            tool: "notes_pin",
            arguments: ["id": id, "pinned": true, "revisionBefore": token],
            defaults: defaults,
            bridge: probe.bridge(scriptID: other),
            runner: runner
        )
        XCTAssertEqual(probe.writes.first?.args["expectedPinned"] as? Bool, false)
        XCTAssertEqual(probe.writes.first?.args["expectedRevisions"] as? [String: String], [id: "r1"])
    }

    func testSectionLinkDryRunMintsTheTokenAndWritesNothing() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        probe.blocksByIdent[id] = [
            previewBlock("Plan", style: "title", styleType: 0),
            previewBlock("Work", style: "heading", styleType: 1),
        ]
        let runner = NoteRunner()
        let result = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: [
                "id": id, "action": "insert_section", "heading": "Work", "position": "below_title",
                "clearExistingSectionLinks": true, "dryRun": true,
            ],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(result["dryRun"] as? Bool, true)
        XCTAssertEqual(result["heading"] as? String, "Work")
        XCTAssertEqual(result["position"] as? String, "belowTitle")
        XCTAssertEqual(result["clearExistingSectionLinks"] as? Bool, true)
        XCTAssertEqual(result["target"] as? String, id)
        XCTAssertNotNil(result["revisionBefore"] as? String)
        XCTAssertTrue(probe.writes.isEmpty)
    }

    // MARK: Preview-depth parity (note-dependent targets resolved at dry run)

    /// Runs a tool call expected to refuse with `code`, against a probe, and
    /// returns the failure. Writes are the probe's to assert on.
    private func previewFailure(
        _ tool: String,
        _ arguments: [String: Any],
        defaults: UserDefaults,
        probe: PreviewProbe,
        runner: NoteRunner
    ) async -> NotesPrivate.Failure? {
        do {
            _ = try await NotesPrivate.run(
                tool: tool,
                arguments: arguments,
                defaults: defaults,
                bridge: probe.bridge(),
                runner: runner
            )
            return nil
        } catch let error as NotesPrivate.Failure { return error } catch { return nil }
    }

    /// `XCTAssertEqual`'s autoclosures cannot await; this compares a preview
    /// failure's code instead.
    private func assertPreviewCode(_ actual: String?, _ expected: String?) {
        XCTAssertEqual(actual, expected)
    }

    private func previewEnabledSuite(writes: Bool = true) -> UserDefaults {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        return defaults
    }

    func testLinkAfterMatchDryRunRefusesMissingAndAmbiguousParagraphs() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        probe.blocksByIdent[id] = [
            previewBlock("Plan", style: "title", styleType: 0),
            previewBlock("Intro paragraph"),
            previewBlock("Intro paragraph"),
            previewBlock("Body"),
        ]
        let runner = NoteRunner()
        let missing =
            [
                "action": "insert_url", "id": id, "url": "https://example.com", "card": false, "afterMatch": "Nope",
                "dryRun": true,
            ] as [String: Any]
        assertPreviewCode(
            await previewFailure("notes_link", missing, defaults: defaults, probe: probe, runner: runner)?.code,
            "paragraph_not_found"
        )
        let ambiguous =
            [
                "action": "insert_url", "id": id, "url": "https://example.com", "card": false,
                "afterMatch": "Intro paragraph", "dryRun": true,
            ] as [String: Any]
        assertPreviewCode(
            await previewFailure("notes_link", ambiguous, defaults: defaults, probe: probe, runner: runner)?.code,
            "ambiguous_paragraph"
        )
        XCTAssertTrue(probe.writes.isEmpty)

        // One matching paragraph (the match normalized as the bridge normalizes
        // it: glyphs gone, ends trimmed) previews, and the apply under the
        // previewed arguments still works.
        probe.blocksByIdent[id] = [previewBlock("Plan", style: "title", styleType: 0), previewBlock("Intro paragraph")]
        let preview = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: [
                "id": id, "action": "insert_url", "url": "https://example.com", "card": false,
                "afterMatch": "  Intro paragraph\u{FFFC} ", "dryRun": true,
            ],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(preview["placement"] as? String, "afterMatch")
        let token = try XCTUnwrap(preview["revisionBefore"] as? String)
        _ = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: [
                "id": id, "action": "insert_url", "url": "https://example.com", "card": false,
                "afterMatch": "  Intro paragraph\u{FFFC} ", "revisionBefore": token,
            ],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["link.url"])
    }

    func testLinkInsertDryRunRefusesMissingAndSelfTargets() async {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        let target = "22222222-3333-4444-5555-666666666666"
        probe.scriptIDByIdent[target] = "x-coredata://STORE/ICNote/p999"
        probe.missingIdents = [target]
        let runner = NoteRunner()
        let missing = await previewFailure(
            "notes_link",
            ["action": "insert", "id": id, "target": target, "dryRun": true],
            defaults: defaults,
            probe: probe,
            runner: runner
        )
        XCTAssertEqual(missing?.code, "note_not_found")
        let selfLink = await previewFailure(
            "notes_link",
            ["action": "insert", "id": id, "target": id, "dryRun": true],
            defaults: defaults,
            probe: probe,
            runner: runner
        )
        XCTAssertEqual(selfLink?.code, "invalid_target")
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testLinkAfterMatchWithGlyphParagraphDefersToTheBridgeDryRun() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        // A paragraph holding a link chip can match by its displayed text, which
        // a block read does not carry; the bridge dry run arbitrates.
        probe.blocksByIdent[id] = [
            previewBlock("Plan", style: "title", styleType: 0),
            previewBlock("See the linked note", objects: ["note_link"]),
        ]
        probe.dryLinkError = NotesPrivate.Failure(
            code: "paragraph_not_found",
            message: "No visible paragraph exactly matches afterMatch"
        )
        let runner = NoteRunner()
        let arguments =
            [
                "action": "insert_url", "id": id, "url": "https://example.com", "card": false,
                "afterMatch": "See the linked note", "dryRun": true,
            ] as [String: Any]
        assertPreviewCode(
            await previewFailure("notes_link", arguments, defaults: defaults, probe: probe, runner: runner)?.code,
            "paragraph_not_found"
        )
        XCTAssertTrue(probe.writes.isEmpty)

        probe.dryLinkError = nil
        let preview = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: arguments,
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertNotNil(preview["revisionBefore"] as? String)
        XCTAssertTrue(probe.writes.isEmpty)
    }

    func testSectionLinkDryRunRefusesMissingAndAmbiguousHeadingAndParagraph() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        probe.blocksByIdent[id] = [
            previewBlock("Plan", style: "title", styleType: 0),
            previewBlock("Work", style: "heading", styleType: 1),
            previewBlock("Work", style: "subheading", styleType: 2),
            previewBlock("Planning", style: "heading", styleType: 1),
        ]
        let paragraphID = "11111111-2222-3333-4444-555555555555"
        probe.paragraphsByIdent[id] = [
            ["text": "Plan", "identifier": "AAAAAAAA-0000-0000-0000-000000000000"],
            ["text": "Work", "identifiers": [paragraphID]],
        ]
        let runner = NoteRunner()
        func section(_ extra: [String: Any]) -> [String: Any] {
            var arguments: [String: Any] = ["action": "insert_section", "id": id, "dryRun": true]
            for (key, value) in extra { arguments[key] = value }
            return arguments
        }
        assertPreviewCode(
            await previewFailure(
                "notes_link",
                section(["heading": "Nope"]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "invalid_request"
        )
        assertPreviewCode(
            await previewFailure(
                "notes_link",
                section(["heading": "Work"]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "ambiguous_paragraph"
        )
        assertPreviewCode(
            await previewFailure(
                "notes_link",
                section(["paragraphId": "99999999-8888-7777-6666-555555555555"]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "invalid_request"
        )
        XCTAssertTrue(probe.writes.isEmpty)

        // A heading contained by exactly one candidate, and a paragraph ID the
        // target carries, preview; so does the first heading when neither is named.
        for arguments in [section(["heading": "planning"]), section(["paragraphId": paragraphID]), section([:])] {
            let preview = try await NotesPrivate.run(
                tool: "notes_link",
                arguments: arguments,
                defaults: defaults,
                bridge: probe.bridge(),
                runner: runner
            )
            XCTAssertNotNil(preview["revisionBefore"] as? String)
        }
        XCTAssertTrue(probe.writes.isEmpty)

        probe.blocksByIdent[id] = [previewBlock("Plan", style: "title", styleType: 0), previewBlock("Body")]
        assertPreviewCode(
            await previewFailure("notes_link", section([:]), defaults: defaults, probe: probe, runner: runner)?.code,
            "invalid_request"
        )
    }

    func testCrossNoteSectionLinkDryRunBindsAndVerifiesTheTarget() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        let target = "22222222-3333-4444-5555-666666666666"
        let targetScript = "x-coredata://STORE/ICNote/p999"
        probe.scriptIDByIdent[id] = other
        probe.scriptIDByIdent[target] = targetScript
        probe.folderByScriptID[targetScript] = "TARGET-FOLDER"
        probe.blocksByIdent[target] = [
            previewBlock("Other", style: "title", styleType: 0),
            previewBlock("Work", style: "heading", styleType: 1),
        ]
        let runner = NoteRunner()
        let base: [String: Any] = [
            "action": "insert_section", "id": id, "target": target, "heading": "Work", "dryRun": true,
        ]
        // No target folder (the builder cannot tell the mixed id forms apart,
        // so the preview must): refused up front.
        assertPreviewCode(
            await previewFailure("notes_link", base, defaults: defaults, probe: probe, runner: runner)?.code,
            "invalid_target_folder"
        )
        // A target folder the note is provably not in: refused up front.
        var wrongFolder = base
        wrongFolder["targetFolderIdentifier"] = "ELSEWHERE"
        assertPreviewCode(
            await previewFailure("notes_link", wrongFolder, defaults: defaults, probe: probe, runner: runner)?.code,
            "folder_changed"
        )
        // A missing target note: refused up front.
        probe.missingIdents = [target]
        var rightFolder = base
        rightFolder["targetFolderIdentifier"] = "TARGET-FOLDER"
        assertPreviewCode(
            await previewFailure("notes_link", rightFolder, defaults: defaults, probe: probe, runner: runner)?.code,
            "note_not_found"
        )
        probe.missingIdents = []
        XCTAssertTrue(probe.writes.isEmpty)

        let preview = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: rightFolder,
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        let token = try XCTUnwrap(preview["revisionBefore"] as? String)
        let bound = try decodeMoveRevision(token, what: "section link")
        XCTAssertEqual(bound.targetNote, targetScript)
        XCTAssertEqual(bound.targetFolder, "f")
        XCTAssertEqual(bound.targetHash, NotesContentHash.hash(of: "Plan"))

        // The apply under the previewed arguments works.
        var apply = rightFolder
        apply.removeValue(forKey: "dryRun")
        apply["revisionBefore"] = token
        _ = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: apply,
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["link.section"])

        // The target's text changed since the preview: stale, nothing written.
        runner.plain = "Changed"
        var changedApply = apply
        changedApply["revisionBefore"] = token
        assertPreviewCode(
            await previewFailure("notes_link", changedApply, defaults: defaults, probe: probe, runner: runner)?.code,
            "stale"
        )
        XCTAssertEqual(probe.writes.map(\.action), ["link.section"])
    }

    func testChecklistSetDryRunRefusesMissingAmbiguousAndOutOfRangeItems() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        probe.checklistTexts = ["Milk", "Eggs", "Milk"]
        let runner = NoteRunner()
        func set(_ extra: [String: Any]) -> [String: Any] {
            var arguments: [String: Any] = ["action": "set", "id": id, "done": true, "dryRun": true]
            for (key, value) in extra { arguments[key] = value }
            return arguments
        }
        assertPreviewCode(
            await previewFailure(
                "notes_checklist",
                set(["text": "Bread"]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "item_not_found"
        )
        assertPreviewCode(
            await previewFailure(
                "notes_checklist",
                set(["text": "milk"]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "item_ambiguous"
        )
        assertPreviewCode(
            await previewFailure(
                "notes_checklist",
                set(["index": 5]),
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "invalid_index"
        )
        XCTAssertTrue(probe.writes.isEmpty)

        // An in-range index and an exact text preview, and the apply works.
        let byIndex = try await NotesPrivate.run(
            tool: "notes_checklist",
            arguments: set(["index": 1]),
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        let token = try XCTUnwrap(byIndex["revisionBefore"] as? String)
        _ = try await NotesPrivate.run(
            tool: "notes_checklist",
            arguments: ["action": "set", "id": id, "done": true, "index": 1, "revisionBefore": token],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["checklist.set"])
        _ = try await NotesPrivate.run(
            tool: "notes_checklist",
            arguments: set(["text": "eggs"]),
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["checklist.set"])
    }

    func testChangeTokenBindsItsArgumentsAndOldTokensStillApply() async throws {
        let defaults = previewEnabledSuite()
        let probe = PreviewProbe()
        probe.scriptIDByIdent[id] = other
        let runner = NoteRunner()

        // Tags: a dry run's token refuses different tags at apply time.
        let tagPreview = try await NotesPrivate.run(
            tool: "notes_native_tags",
            arguments: ["action": "add", "id": id, "tags": ["a"], "dryRun": true],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        let tagToken = try XCTUnwrap(tagPreview["revisionBefore"] as? String)
        assertPreviewCode(
            await previewFailure(
                "notes_native_tags",
                ["action": "add", "id": id, "tags": ["b"], "revisionBefore": tagToken],
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "stale"
        )
        XCTAssertTrue(probe.writes.isEmpty)
        _ = try await NotesPrivate.run(
            tool: "notes_native_tags",
            arguments: ["action": "add", "id": id, "tags": ["a"], "revisionBefore": tagToken],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["tags.change"])

        // Table create: a dry run's token refuses different rows at apply time.
        let tablePreview = try await NotesPrivate.run(
            tool: "notes_table",
            arguments: ["action": "create", "id": id, "rows": [["a"]], "dryRun": true],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        let tableToken = try XCTUnwrap(tablePreview["revisionBefore"] as? String)
        assertPreviewCode(
            await previewFailure(
                "notes_table",
                ["action": "create", "id": id, "rows": [["b"]], "revisionBefore": tableToken],
                defaults: defaults,
                probe: probe,
                runner: runner
            )?.code,
            "stale"
        )
        XCTAssertEqual(probe.writes.map(\.action), ["tags.change"])

        // A token minted before arguments were bound carries no digest and
        // still applies under its note, folder, and hash.
        let oldToken = encodeMoveRevision(
            MoveRevision(note: other, folder: "f", hash: NotesContentHash.hash(of: "Plan"))
        )
        _ = try await NotesPrivate.run(
            tool: "notes_native_tags",
            arguments: ["action": "add", "id": id, "tags": ["anything"], "revisionBefore": oldToken],
            defaults: defaults,
            bridge: probe.bridge(),
            runner: runner
        )
        XCTAssertEqual(probe.writes.map(\.action), ["tags.change", "tags.change"])
    }

    func testCreateMarkdownTitleBecomesAHeadingOnlyWhenNeeded() throws {
        XCTAssertEqual(NotesPrivate.createMarkdownBody(title: "T", markdown: "body"), "# T\n\nbody")
        XCTAssertEqual(NotesPrivate.createMarkdownBody(title: "T", markdown: "\n# Own\n\nbody"), "\n# Own\n\nbody")
        let r = try request(
            "notes_create_markdown",
            ["markdown": "text", "title": "Plan", "folder": "Work/Docs", "account": "iCloud"]
        )
        XCTAssertEqual(r.action, "create_markdown")
        XCTAssertEqual(r.args["markdown"] as? String, "# Plan\n\ntext")
        XCTAssertEqual(r.args["folder"] as? String, "Work/Docs")
        XCTAssertEqual(r.args["account"] as? String, "iCloud")
        XCTAssertEqual(failure("notes_create_markdown", ["markdown": "x", "title": "a\nb"])?.code, "invalid_title")
        XCTAssertEqual(failure("notes_create_markdown", [:])?.code, "missing_markdown")
    }

    // MARK: Request JSON and responses

    func testRequestJSONIsStable() throws {
        let r = try request("notes_pin", ["id": id, "pinned": true])
        let object = try JSONSerialization.jsonObject(with: Data(r.json.utf8)) as? [String: Any]
        XCTAssertEqual(object?["action"] as? String, "pin")
        XCTAssertEqual((object?["args"] as? [String: Any])?["id"] as? String, id)
    }

    func testParseSuccessAndFailure() throws {
        let ok = try NotesPrivate.parse(response: #"{"ok":true,"result":{"verified":true,"id":"x"}}"#)
        XCTAssertEqual(ok["id"] as? String, "x")
        XCTAssertThrowsError(
            try NotesPrivate.parse(response: #"{"ok":false,"error":{"code":"not_found","message":"No note"}}"#)
        ) { error in
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "not_found")
            XCTAssertEqual((error as? NotesPrivate.Failure)?.message, "No note")
        }
        XCTAssertThrowsError(try NotesPrivate.parse(response: "")) { error in
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "bridge_failed")
        }
        XCTAssertThrowsError(try NotesPrivate.parse(response: "not json"))
    }

    func testShapeReportsVerifiedAndWarns() {
        let good = NotesPrivate.shape(["verified": true], isWrite: true)
        XCTAssertEqual(good["verified"] as? Bool, true)
        XCTAssertNil(good["warning"])
        let bad = NotesPrivate.shape(["verified": false], isWrite: true)
        XCTAssertEqual(bad["verified"] as? Bool, false)
        XCTAssertNotNil(bad["warning"])
        let missing = NotesPrivate.shape([:], isWrite: true)
        XCTAssertEqual(missing["verified"] as? Bool, false)
        XCTAssertNotNil(missing["warning"])
        let read = NotesPrivate.shape(["tags": []], isWrite: false)
        XCTAssertNil(read["verified"])
        XCTAssertNil(read["warning"])
    }

    // MARK: Links in written text

    func testWritesAskTheBridgeToLinkAddressesOnlyWhenToldTo() throws {
        let calls: [(String, [String: Any])] = [
            ("notes_append_rich", ["id": id, "content": "a", "expectedContentHash": "h"]),
            ("notes_create_markdown", ["markdown": "a"]),
            ("notes_checklist", ["action": "add", "id": id, "items": ["a"]]),
            ("notes_table", ["action": "create", "id": id, "rows": [["a"]]]),
        ]
        for (tool, arguments) in calls {
            XCTAssertNil(try request(tool, arguments).args["linkify"], tool)
            let off = try request(tool, arguments.merging(["linkify": false]) { _, new in new })
            XCTAssertEqual(off.args["linkify"] as? Bool, false, tool)
            XCTAssertEqual(
                failure(tool, arguments.merging(["linkify": "no"]) { _, new in new })?.code,
                "invalid_linkify",
                tool
            )
        }
        // Reads and a checklist's set take no such option.
        XCTAssertEqual(
            failure("notes_checklist", ["action": "set", "id": id, "index": 0, "done": true, "linkify": true])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_table", ["action": "get", "id": id, "linkify": true])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(NotesEdit.allowedProperties.contains("linkify"), true)
    }

    func testAnEditCallTakesLinkify() throws {
        let edits: [[String: Any]] = [["op": "replace_paragraph", "paragraph": ["index": 1], "with": "x"]]
        let base: [String: Any] = ["id": id, "expectedContentHash": "h", "edits": edits]
        XCTAssertTrue(try NotesEdit.parse(base).linkify)
        XCTAssertFalse(try NotesEdit.parse(base.merging(["linkify": false]) { _, new in new }).linkify)
    }

    // MARK: Link cards

    func testInsertURLRequests() throws {
        let card = try request("notes_link", ["action": "insert_url", "id": id, "url": "https://example.com/a?b=1"])
        XCTAssertEqual(card.action, "link.url")
        XCTAssertEqual(card.args["url"] as? String, "https://example.com/a?b=1")
        XCTAssertEqual(card.args["card"] as? Bool, true)
        let plain = try request(
            "notes_link",
            ["action": "insert_url", "id": id, "url": "http://example.com", "card": false, "label": "Example"]
        )
        XCTAssertEqual(plain.args["card"] as? Bool, false)
        XCTAssertEqual(plain.args["label"] as? String, "Example")
        for bad in ["ftp://example.com", "javascript:alert(1)", "https://", "example.com", "https://exa mple.com"] {
            XCTAssertEqual(
                failure("notes_link", ["action": "insert_url", "id": id, "url": bad])?.code,
                "invalid_url",
                bad
            )
        }
        XCTAssertEqual(failure("notes_link", ["action": "insert_url", "id": id])?.code, "missing_url")
        XCTAssertEqual(
            failure("notes_link", ["action": "insert_url", "id": id, "url": "https://example.com", "target": other])?
                .code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "insert", "id": id, "target": other, "url": "https://example.com"])?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_link", ["action": "get", "id": id, "card": true])?.code,
            "invalid_arguments"
        )
    }

    private struct StubCards: NotesLinkCardFetching {
        var preview: NotesLinkCards.Preview?
        func preview(for url: URL) async -> NotesLinkCards.Preview? { preview }
    }

    private func insertURL(preview: NotesLinkCards.Preview?, card: Bool = true) async throws
        -> (requests: [NotesPrivate.Request], result: [String: Any])
    {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let sent = SentRequests()
        let result = try await NotesPrivate.run(
            tool: "notes_link",
            arguments: ["action": "insert_url", "id": id, "url": "https://example.com/page", "card": card],
            defaults: defaults,
            bridge: { request in
                sent.requests.append(request)
                return ["verified": true, "kind": request.args["card"] as? Bool == true ? "card" : "link"]
            },
            cards: StubCards(preview: preview)
        )
        return (sent.requests, result)
    }

    private final class SentRequests: @unchecked Sendable {
        var requests: [NotesPrivate.Request] = []
    }

    func testALinkCardCarriesThePreviewToTheBridge() async throws {
        let preview = NotesLinkCards.Preview(
            title: "Page",
            summary: nil,
            metadata: Data([1, 2]),
            image: Data([3]),
            imageWidth: 640,
            imageHeight: 360
        )
        let ran = try await insertURL(preview: preview)
        let args = try XCTUnwrap(ran.requests.last?.args)
        XCTAssertEqual(args["card"] as? Bool, true)
        XCTAssertEqual(args["cardMetadata"] as? String, Data([1, 2]).base64EncodedString())
        XCTAssertEqual(args["cardTitle"] as? String, "Page")
        XCTAssertNil(args["cardSummary"])
        XCTAssertEqual(args["cardImage"] as? String, Data([3]).base64EncodedString())
        XCTAssertEqual(args["cardImageWidth"] as? Int, 640)
        XCTAssertEqual(args["cardImageHeight"] as? Int, 360)
        XCTAssertNil(ran.result["cardNote"])
        XCTAssertEqual(ran.result["kind"] as? String, "card")
    }

    func testALinkCardFallsBackToAPlainLinkWhenThePreviewCannotBeFetched() async throws {
        let ran = try await insertURL(preview: nil)
        let args = try XCTUnwrap(ran.requests.last?.args)
        XCTAssertEqual(args["card"] as? Bool, false)
        XCTAssertNil(args["cardMetadata"])
        XCTAssertEqual(ran.result["cardNote"] as? String, NotesLinkCards.fallbackNote)
        XCTAssertEqual(ran.result["kind"] as? String, "link")
    }

    func testAPlainLinkNeverFetchesAPreview() async throws {
        let preview = NotesLinkCards.Preview(title: "Page", summary: nil, metadata: Data([1]))
        let ran = try await insertURL(preview: preview, card: false)
        XCTAssertNil(ran.requests.last?.args["cardMetadata"])
        XCTAssertNil(ran.result["cardNote"])
    }

    func testAnImageWithoutASizeIsLeftOut() {
        let preview = NotesLinkCards.Preview(title: nil, summary: nil, metadata: Data([1]), image: Data([3]))
        let args = NotesLinkCards.args(["url": "https://example.com"], adding: preview)
        XCTAssertNil(args["cardImage"])
        XCTAssertNil(args["cardTitle"])
    }

    // MARK: Link attribute (bridge rules)

    private typealias Linker =
        @convention(c) (AnyObject, Selector, NSAttributedString, NSRange, UnsafeMutablePointer<UInt>?)
        -> NSAttributedString

    private func linked(_ text: NSAttributedString, range: NSRange? = nil) throws -> (NSAttributedString, UInt) {
        let target = try XCTUnwrap(NSClassFromString("IMCPNotesRules")) as AnyObject
        let selector = Selector(("linkedAttributedString:inRange:added:"))
        let method = try XCTUnwrap(class_getClassMethod(NSClassFromString("IMCPNotesRules"), selector))
        let call = unsafeBitCast(method_getImplementation(method), to: Linker.self)
        var added: UInt = 0
        let result = call(target, selector, text, range ?? NSRange(location: 0, length: text.length), &added)
        return (result, added)
    }

    func testAddressesAreFoundAsRangesOfTheText() throws {
        let text = "Map https://www.gtabase.com/gta-6/map/ (zoomable), readme.md, a@b.example"
        let found = try XCTUnwrap(try rules("linkRangesInText:", text) as? [[String: Any]])
        XCTAssertEqual(
            found.map { $0["url"] as? String },
            ["https://www.gtabase.com/gta-6/map/", "mailto:a@b.example"]
        )
        let first = try XCTUnwrap(found.first)
        let range = NSRange(
            location: try XCTUnwrap(first["location"] as? Int),
            length: try XCTUnwrap(first["length"] as? Int)
        )
        XCTAssertEqual((text as NSString).substring(with: range), "https://www.gtabase.com/gta-6/map/")
    }

    func testTheLinkAttributeIsNSLinkOnTheAddressOnly() throws {
        let text = NSAttributedString(string: "Best map: https://www.gtabase.com/gta-6/map/ (zoomable)")
        let (result, added) = try linked(text)
        XCTAssertEqual(added, 1)
        var found: [(String, URL)] = []
        result.enumerateAttribute(.link, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            if let url = value as? URL { found.append(((result.string as NSString).substring(with: range), url)) }
        }
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.0, "https://www.gtabase.com/gta-6/map/")
        XCTAssertEqual(found.first?.1.absoluteString, "https://www.gtabase.com/gta-6/map/")
        // Nothing else about the text changes.
        XCTAssertEqual(result.string, text.string)
    }

    func testAnExistingLinkAndTextOutsideTheRangeAreLeftAlone() throws {
        let existing = NSMutableAttributedString(string: "https://a.example https://b.example")
        existing.addAttribute(
            .link,
            value: URL(string: "https://elsewhere.example")!,
            range: NSRange(location: 0, length: 17)
        )
        let (result, added) = try linked(existing)
        XCTAssertEqual(added, 1)
        XCTAssertEqual(
            result.attribute(.link, at: 0, effectiveRange: nil) as? URL,
            URL(string: "https://elsewhere.example")
        )
        XCTAssertEqual(result.attribute(.link, at: 20, effectiveRange: nil) as? URL, URL(string: "https://b.example"))

        let both = NSAttributedString(string: "https://a.example https://b.example")
        let (partial, count) = try linked(both, range: NSRange(location: 18, length: 17))
        XCTAssertEqual(count, 1)
        XCTAssertNil(partial.attribute(.link, at: 0, effectiveRange: nil))
        XCTAssertNotNil(partial.attribute(.link, at: 20, effectiveRange: nil))
    }

    // MARK: Smart folders

    private var smartQuery: [String: Any] {
        ["entity": "note", "type": ["and": [["tag": "Coding"]]]]
    }

    private var smartQueryText: String {
        "{\"entity\":\"note\",\"type\":{\"and\":[{\"tag\":\"Coding\"}]}}"
    }

    func testCreateSmartFolderBuilder() throws {
        let fromText = try request(
            "notes_create_smart_folder",
            ["title": "Coding", "queryJSON": smartQueryText, "account": "iCloud"]
        )
        XCTAssertEqual(fromText.action, "smartfolder.create")
        XCTAssertEqual(fromText.args["title"] as? String, "Coding")
        XCTAssertEqual(fromText.args["account"] as? String, "iCloud")
        XCTAssertNil(fromText.args["repairExisting"])
        XCTAssertNil(fromText.args["ifCurrentQueryJSON"])

        // The object form and the name spelling land on the same bridge request.
        let fromObject = try request(
            "notes_create_smart_folder",
            ["name": "Coding", "queryJSON": smartQuery]
        )
        XCTAssertEqual(fromObject.args["title"] as? String, "Coding")
        XCTAssertEqual(fromObject.args["queryJSON"] as? String, fromText.args["queryJSON"] as? String)
        XCTAssertNil(fromObject.args["account"])
        let stored = try XCTUnwrap(fromObject.args["queryJSON"] as? String)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["entity"] as? String, "note")

        // The snake spelling carries the same query.
        let fromSnake = try request(
            "notes_create_smart_folder",
            ["title": "Coding", "query_json": smartQueryText, "parent": "Work"]
        )
        XCTAssertEqual(fromSnake.args["parent"] as? String, "Work")
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "queryJSON": smartQueryText, "query_json": "{\"entity\":\"note\"}"]
            )?.code,
            "invalid_arguments"
        )

        // Repair takes both halves together, and only together.
        let repair = try request(
            "notes_create_smart_folder",
            [
                "title": "Coding", "queryJSON": ["entity": "note", "type": ["pinned": true]],
                "repairExisting": true, "ifCurrentQueryJSON": smartQueryText,
            ]
        )
        XCTAssertEqual(repair.args["repairExisting"] as? Bool, true)
        XCTAssertEqual(repair.args["ifCurrentQueryJSON"] as? String, fromText.args["queryJSON"] as? String)
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "queryJSON": smartQueryText, "repairExisting": true]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "queryJSON": smartQueryText, "ifCurrentQueryJSON": smartQueryText]
            )?.code,
            "invalid_arguments"
        )

        XCTAssertEqual(
            failure("notes_create_smart_folder", ["queryJSON": smartQueryText])?.code,
            "missing_title"
        )
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "One\nTwo", "queryJSON": smartQueryText]
            )?.code,
            "invalid_title"
        )
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "name": "Other", "queryJSON": smartQueryText]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "queryJSON": smartQueryText, "account": "iCloud", "parent": "Work"]
            )?.code,
            "invalid_arguments"
        )
        XCTAssertEqual(
            failure("notes_create_smart_folder", ["title": "Coding"])?.code,
            "missing_queryJSON"
        )
        XCTAssertEqual(
            failure("notes_create_smart_folder", ["title": "Coding", "queryJSON": "[1,2]"])?.code,
            "invalid_queryJSON"
        )
        XCTAssertEqual(
            failure("notes_create_smart_folder", ["title": "Coding", "queryJSON": 3])?.code,
            "invalid_queryJSON"
        )
        XCTAssertEqual(
            failure(
                "notes_create_smart_folder",
                ["title": "Coding", "queryJSON": smartQueryText, "folder": "Work"]
            )?.code,
            "unknown_property"
        )
        XCTAssertTrue(
            NotesPrivate.isWrite(
                tool: "notes_create_smart_folder",
                arguments: ["title": "Coding", "queryJSON": smartQueryText]
            )
        )
    }

    func testDeleteSmartFolderBuilder() throws {
        let dry = try request(
            "notes_delete_smart_folder",
            [
                "identifier": "FOLDER-UUID", "ifTitle": "Old", "ifCurrentQueryJSON": smartQuery,
                "ifAccountIdentifier": "ACCOUNT-UUID", "ifRoot": true, "dryRun": true,
            ]
        )
        XCTAssertEqual(dry.action, "smartfolder.delete")
        XCTAssertEqual(dry.args["identifier"] as? String, "FOLDER-UUID")
        XCTAssertEqual(dry.args["dryRun"] as? Bool, true)
        XCTAssertTrue(dry.args["ifParentIdentifier"] is NSNull)
        XCTAssertNil(dry.args["ifRevision"])
        let stored = try XCTUnwrap(dry.args["ifCurrentQueryJSON"] as? String)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["entity"] as? String, "note")

        // The apply carries the parent guard and the dry run's revision.
        let apply = try request(
            "notes_delete_smart_folder",
            [
                "id": "x-coredata://STORE/ICFolder/p7", "if_title": "Old",
                "if_current_query_json": smartQueryText, "ifAccountIdentifier": "ACCOUNT-UUID",
                "ifParentIdentifier": "PARENT-UUID", "ifRevision": "sha256:abc",
            ]
        )
        XCTAssertEqual(apply.args["identifier"] as? String, "x-coredata://STORE/ICFolder/p7")
        XCTAssertEqual(apply.args["ifTitle"] as? String, "Old")
        XCTAssertEqual(apply.args["ifParentIdentifier"] as? String, "PARENT-UUID")
        XCTAssertEqual(apply.args["ifRevision"] as? String, "sha256:abc")
        XCTAssertEqual(apply.args["dryRun"] as? Bool, false)

        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_delete_smart_folder", arguments: ["dryRun": true]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_delete_smart_folder", arguments: ["dry_run": true]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_delete_smart_folder", arguments: ["dryRun": false]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_delete_smart_folder", arguments: [:]))

        func refusal(_ args: [String: Any]) -> String? { failure("notes_delete_smart_folder", args)?.code }
        let base: [String: Any] = [
            "identifier": "FOLDER-UUID", "ifTitle": "Old", "ifCurrentQueryJSON": smartQueryText,
            "ifAccountIdentifier": "ACCOUNT-UUID", "ifRoot": true,
        ]
        XCTAssertEqual(
            refusal(base.merging(["dryRun": true, "ifRevision": "sha256:abc"]) { _, new in new }),
            "invalid_arguments"
        )
        XCTAssertEqual(refusal(base), "missing_ifRevision")
        XCTAssertEqual(
            refusal(base.merging(["ifParentIdentifier": "PARENT-UUID", "dryRun": true]) { _, new in new }),
            "invalid_arguments"
        )
        var noParent = base
        noParent.removeValue(forKey: "ifRoot")
        XCTAssertEqual(refusal(noParent.merging(["dryRun": true]) { _, new in new }), "missing_ifParentIdentifier")
        var noID = base
        noID.removeValue(forKey: "identifier")
        XCTAssertEqual(refusal(noID.merging(["dryRun": true]) { _, new in new }), "missing_identifier")
        var noTitle = base
        noTitle.removeValue(forKey: "ifTitle")
        XCTAssertEqual(refusal(noTitle.merging(["dryRun": true]) { _, new in new }), "missing_ifTitle")
        var noAccount = base
        noAccount.removeValue(forKey: "ifAccountIdentifier")
        XCTAssertEqual(refusal(noAccount.merging(["dryRun": true]) { _, new in new }), "missing_ifAccountIdentifier")
        var noQuery = base
        noQuery.removeValue(forKey: "ifCurrentQueryJSON")
        XCTAssertEqual(refusal(noQuery.merging(["dryRun": true]) { _, new in new }), "missing_ifCurrentQueryJSON")
        XCTAssertEqual(
            refusal(base.merging(["id": "OTHER-UUID", "dryRun": true]) { _, new in new }),
            "invalid_arguments"
        )
    }

    func testSmartFolderWritesFollowTheChangeSettingAndDryRunsDoNot() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        var seen: [NotesPrivate.Request] = []
        let bridge: NotesPrivate.Bridge = { request in
            seen.append(request)
            if request.args["dryRun"] as? Bool == true {
                return ["status": "planned", "dryRun": true, "revisionBefore": "sha256:plan"]
            }
            return ["identifier": "FOLDER-UUID", "verified": false]
        }
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_create_smart_folder",
                arguments: ["title": "Coding", "queryJSON": smartQueryText],
                defaults: defaults,
                bridge: bridge
            )
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertEqual(error.code, "writes_disabled")
        }
        XCTAssertTrue(seen.isEmpty, "a refused create must not reach the bridge")

        let planned = try await NotesPrivate.run(
            tool: "notes_delete_smart_folder",
            arguments: [
                "identifier": "FOLDER-UUID", "ifTitle": "Old", "ifCurrentQueryJSON": smartQueryText,
                "ifAccountIdentifier": "ACCOUNT-UUID", "ifRoot": true, "dryRun": true,
            ],
            defaults: defaults,
            bridge: bridge
        )
        XCTAssertEqual(seen.first?.action, "smartfolder.delete")
        XCTAssertEqual(planned["revisionBefore"] as? String, "sha256:plan")
        XCTAssertNil(planned["verified"], "a dry run is a read, so nothing is shaped as a write")

        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let created = try await NotesPrivate.run(
            tool: "notes_create_smart_folder",
            arguments: ["title": "Coding", "queryJSON": smartQueryText],
            defaults: defaults,
            bridge: bridge
        )
        XCTAssertEqual(seen.last?.action, "smartfolder.create")
        XCTAssertEqual(created["verified"] as? Bool, false)
        XCTAssertNotNil(created["warning"] as? String, "an unverified write read back warns")
    }

    func testSmartFolderToolAnnotationsFollowTheWritesSwitch() throws {
        let tools = NotesPrivateTools.all(defaults: suite())
        // Create is a write. Delete's dry run is a read, so with writes off in
        // this suite it is offered read-only like notes_edit (and its handler
        // refuses an actual delete), instead of vanishing from the list.
        let create = try XCTUnwrap(tools.first { $0.name == "notes_create_smart_folder" })
        XCTAssertEqual(create.annotations.readOnlyHint, false)
        XCTAssertEqual(create.annotations.destructiveHint, false)
        let delete = try XCTUnwrap(tools.first { $0.name == "notes_delete_smart_folder" })
        XCTAssertEqual(delete.annotations.readOnlyHint, true)
        XCTAssertEqual(delete.annotations.destructiveHint, false)
        for tool in [create, delete] {
            let data = try JSONEncoder().encode(tool.inputSchema)
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], tool.name)
            XCTAssertEqual(schema["type"] as? String, "object", tool.name)
        }
    }

    // MARK: Sync nudge and push

    func testSyncToolsAreWrites() {
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_sync_nudge", arguments: [:]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_sync_nudge", arguments: ["ids": [id]]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_sync_push", arguments: [:]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_sync_push", arguments: ["timeout": 5]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_sync_push", arguments: ["verifyFolders": ["F"]]))
    }

    /// Stand-in Notes for the sync tools: pending reads are scripted, touches recorded, and Notes starts
    /// (and stays) running unless a test says otherwise. Nothing real is asked of Notes.
    private func syncNudgeEnvironment(recorder: SyncFake) -> NotesUploadNudge.Environment {
        .init(
            isNotesRunning: { recorder.running },
            pendingNoteIDs: { [recorder] among in
                recorder.recordAsk(among)
                return recorder.next()?.filter { among.contains($0) }
            },
            allPendingNoteIDs: { [recorder] in recorder.next() },
            touch: { [recorder] ids in
                recorder.recordTouch(ids)
                return ids
            },
            sleep: { _ in }
        )
    }

    private func syncPushEnvironment(recorder: SyncFake) -> NotesSyncPush.Environment {
        .init(
            isNotesRunning: { recorder.running },
            quitNotes: {
                recorder.quitCalls += 1
                recorder.running = false
            },
            launchNotes: {
                recorder.launchCalls += 1
                recorder.running = true
            },
            syncStatus: {
                recorder.statusCalls += 1
                return ["uploadPending": 0]
            },
            resolveFolders: { [recorder] specs, account in
                try NotesSyncPush.resolve(specs, account: account, in: recorder.folderRecords)
            },
            folderAdoptionCounts: { [recorder] _, _, _ in recorder.nextAdoption() },
            sleep: { _ in }
        )
    }

    private func syncDefaults(writes: Bool) -> UserDefaults {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        return defaults
    }

    func testSyncNudgeRunsThroughTheGateAndReportsTheOutcome() async throws {
        let recorder = SyncFake(script: [[id], []])
        let result = try await NotesPrivate.run(
            tool: "notes_sync_nudge",
            arguments: ["timeout": 30, "wait": 0],
            defaults: syncDefaults(writes: true),
            syncNudgeEnvironment: syncNudgeEnvironment(recorder: recorder)
        )
        XCTAssertEqual(result["status"] as? String, "uploaded")
        XCTAssertEqual(result["verified"] as? Bool, true)
        XCTAssertEqual(result["touched"] as? [String], [id])
        XCTAssertEqual(result["pending"] as? [String], [])
        XCTAssertEqual(recorder.touched, [[id]])
    }

    func testSyncNudgeTimedOutIsUnverifiedAndWarns() async throws {
        let recorder = SyncFake(script: [[id]])
        let result = try await NotesPrivate.run(
            tool: "notes_sync_nudge",
            arguments: ["ids": [id], "timeout": 1, "wait": 0],
            defaults: syncDefaults(writes: true),
            syncNudgeEnvironment: syncNudgeEnvironment(recorder: recorder)
        )
        XCTAssertEqual(result["status"] as? String, "timed_out")
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertNotNil(result["warning"] as? String)
        XCTAssertEqual(result["pending"] as? [String], [id])
    }

    func testSyncPushRunsThroughTheGateAndReportsTheRelaunch() async throws {
        let recorder = SyncFake(script: [])
        let result = try await NotesPrivate.run(
            tool: "notes_sync_push",
            arguments: ["timeout": 30],
            defaults: syncDefaults(writes: true),
            syncPushEnvironment: syncPushEnvironment(recorder: recorder)
        )
        XCTAssertEqual(result["status"] as? String, "scheduled")
        XCTAssertEqual(result["uploadVerified"] as? Bool, false)
        XCTAssertEqual(result["verified"] as? Bool, true)
        XCTAssertEqual(result["timeout"] as? Int, 30)
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.launchCalls, 1)
        XCTAssertEqual(recorder.statusCalls, 1)
    }

    func testSyncPushTimeoutIsShortenedForAPhoneCaller() async throws {
        let recorder = SyncFake(script: [])
        let result = try await ToolCallContext.$siriConfirmed.withValue(true) {
            try await NotesPrivate.run(
                tool: "notes_sync_push",
                arguments: ["timeout": 120],
                defaults: syncDefaults(writes: true),
                syncPushEnvironment: syncPushEnvironment(recorder: recorder)
            )
        }
        XCTAssertEqual(result["status"] as? String, "scheduled")
        XCTAssertEqual(result["timeout"] as? Int, Int(NotesPrivate.phoneSyncPushTimeoutCap.components.seconds))
        let warnings = try XCTUnwrap(result["warnings"] as? [String])
        XCTAssertTrue(warnings.first?.contains("shortened") == true, "\(warnings)")
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.launchCalls, 1)
    }

    func testSyncPushTimeoutIsShortenedForASiriNamedCaller() async throws {
        let recorder = SyncFake(script: [])
        let result = try await ToolCallContext.$clientName.withValue("Siri on Oliver's iPhone") {
            try await NotesPrivate.run(
                tool: "notes_sync_push",
                arguments: ["timeout": 120],
                defaults: syncDefaults(writes: true),
                syncPushEnvironment: syncPushEnvironment(recorder: recorder)
            )
        }
        XCTAssertEqual(result["timeout"] as? Int, Int(NotesPrivate.phoneSyncPushTimeoutCap.components.seconds))
    }

    func testSyncNudgeTimeoutIsShortenedForAPhoneCaller() async throws {
        let recorder = SyncFake(script: [[id], []])
        let result = try await ToolCallContext.$siriConfirmed.withValue(true) {
            try await NotesPrivate.run(
                tool: "notes_sync_nudge",
                arguments: ["timeout": 300, "wait": 0],
                defaults: syncDefaults(writes: true),
                syncNudgeEnvironment: syncNudgeEnvironment(recorder: recorder)
            )
        }
        XCTAssertEqual(result["timeout"] as? Int, Int(NotesPrivate.phoneSyncNudgeTimeoutCap.components.seconds))
        let warnings = try XCTUnwrap(result["warnings"] as? [String])
        XCTAssertTrue(warnings.first?.contains("shortened") == true, "\(warnings)")
    }

    func testSyncPushVerifyFolderRunsThroughTheGateAndReportsAdoption() async throws {
        let recorder = SyncFake(script: [])
        recorder.folderRecords = [
            .init(
                identifier: "8F1B2C3D-0000-4000-8000-00000000AAAA",
                name: "Agent Inbox",
                account: "iCloud",
                parent: nil,
                parentIdentifier: ""
            )
        ]
        recorder.adoptionScript = [.init(flat: 1, nested: 0)]
        let result = try await NotesPrivate.run(
            tool: "notes_sync_push",
            arguments: ["timeout": 30, "verifyFolder": "8F1B2C3D-0000-4000-8000-00000000AAAA"],
            defaults: syncDefaults(writes: true),
            syncPushEnvironment: syncPushEnvironment(recorder: recorder)
        )
        XCTAssertEqual(result["status"] as? String, "scheduled")
        XCTAssertEqual(result["verified"] as? Bool, true)
        XCTAssertEqual(result["uploadVerified"] as? Bool, false)
        let entry = try XCTUnwrap((result["folderVerification"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, true)
        XCTAssertEqual(entry["reason"] as? String, "adopted")
        XCTAssertEqual(entry["saved"] as? Bool, true)
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.launchCalls, 1)
        XCTAssertEqual(recorder.statusCalls, 1)
        XCTAssertEqual(recorder.adoptionCalls, 1)
    }

    func testSyncPushVerifyFolderNotAdoptedIsUnverified() async throws {
        let recorder = SyncFake(script: [])
        recorder.folderRecords = [
            .init(
                identifier: "8F1B2C3D-0000-4000-8000-00000000AAAA",
                name: "Agent Inbox",
                account: "iCloud",
                parent: nil,
                parentIdentifier: ""
            )
        ]
        recorder.adoptionScript = [.init(flat: 0, nested: 0)]
        let result = try await NotesPrivate.run(
            tool: "notes_sync_push",
            arguments: ["timeout": 1, "verifyFolders": ["Agent Inbox"]],
            defaults: syncDefaults(writes: true),
            syncPushEnvironment: syncPushEnvironment(recorder: recorder)
        )
        XCTAssertEqual(result["status"] as? String, "verification_failed")
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertNotNil(result["warning"] as? String)
        let entry = try XCTUnwrap((result["folderVerification"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["adoptedByNotes"] as? Bool, false)
        XCTAssertEqual(entry["reason"] as? String, "not_adopted")
        let warnings = try XCTUnwrap(result["warnings"] as? [String])
        XCTAssertTrue(warnings.first?.contains("Agent Inbox") == true, "\(warnings)")
        XCTAssertGreaterThan(recorder.adoptionCalls, 1)
    }

    func testSyncToolsRefuseWhileWritesAreOffWithoutTouchingAnything() async {
        for (tool, arguments) in [
            ("notes_sync_nudge", ["timeout": 30] as [String: Any]),
            ("notes_sync_push", ["timeout": 30] as [String: Any]),
        ] {
            let recorder = SyncFake(script: [[id]])
            do {
                _ = try await NotesPrivate.run(
                    tool: tool,
                    arguments: arguments,
                    defaults: syncDefaults(writes: false),
                    syncNudgeEnvironment: syncNudgeEnvironment(recorder: recorder),
                    syncPushEnvironment: syncPushEnvironment(recorder: recorder)
                )
                XCTFail("expected writes_disabled for \(tool)")
            } catch let error as NotesPrivate.Failure {
                XCTAssertEqual(error.code, "writes_disabled", tool)
            } catch { XCTFail("\(error)") }
            XCTAssertTrue(recorder.touched.isEmpty, tool)
            XCTAssertEqual(recorder.quitCalls, 0, tool)
            XCTAssertEqual(recorder.launchCalls, 0, tool)
        }
    }

    func testSyncToolArgumentsAreValidatedBeforeAnythingRuns() async {
        let recorder = SyncFake(script: [[id]])
        recorder.folderRecords = [
            .init(
                identifier: "AAAAAAAA-0000-4000-8000-000000000001",
                name: "F",
                account: "iCloud",
                parent: nil,
                parentIdentifier: ""
            )
        ]
        recorder.adoptionScript = [.init(flat: 1, nested: 0)]
        let environment = syncNudgeEnvironment(recorder: recorder)
        let push = syncPushEnvironment(recorder: recorder)
        func code(_ tool: String, _ arguments: [String: Any]) async -> String? {
            do {
                _ = try await NotesPrivate.run(
                    tool: tool,
                    arguments: arguments,
                    defaults: syncDefaults(writes: true),
                    syncNudgeEnvironment: environment,
                    syncPushEnvironment: push
                )
                return nil
            } catch let error as NotesPrivate.Failure { return error.code } catch { return "\(error)" }
        }
        func check(_ tool: String, _ arguments: [String: Any], _ expected: String?) async {
            let actual = await code(tool, arguments)
            XCTAssertEqual(actual, expected, "\(tool) \(arguments)")
        }
        await check("notes_sync_nudge", ["timeout": 0], "invalid_timeout")
        await check("notes_sync_nudge", ["timeout": 601], "invalid_timeout")
        await check("notes_sync_nudge", ["timeout": 1.5], "invalid_timeout")
        await check("notes_sync_nudge", ["timeout": "30"], "invalid_timeout")
        await check("notes_sync_nudge", ["wait": -1], "invalid_wait")
        await check("notes_sync_nudge", ["wait": 61], "invalid_wait")
        await check("notes_sync_nudge", ["ids": []], "invalid_ids")
        await check("notes_sync_nudge", ["ids": ["nope"]], "invalid_id")
        XCTAssertTrue(recorder.touched.isEmpty)
        await check(
            "notes_sync_nudge",
            ["ids": ["8f3c2d10-1111-4222-8333-444455556666", "8F3C2D10-1111-4222-8333-444455556666"]],
            nil
        )
        await check("notes_sync_nudge", ["bogus": 1], "unknown_property")
        await check("notes_sync_push", ["timeout": 0], "invalid_timeout")
        await check("notes_sync_push", ["verifyFolderz": ["F"]], "unknown_property")
        await check(
            "notes_sync_push",
            ["verifyFolder": "F", "verifyFolders": ["F"]],
            "invalid_arguments"
        )
        await check("notes_sync_push", ["verifyFolders": []], "invalid_verifyFolders")
        await check("notes_sync_push", ["verifyFolders": [""]], "invalid_verifyFolders")
        await check("notes_sync_push", ["verifyFolders": [1]], "invalid_verifyFolders")
        await check("notes_sync_push", ["verifyFolder": ""], "invalid_verifyFolder")
        await check("notes_sync_push", ["account": "iCloud"], "invalid_arguments")
        await check("notes_sync_push", ["verifyFolder": "Missing"], "folder_not_found")
        XCTAssertEqual(recorder.quitCalls, 0)
        await check("notes_sync_push", ["verifyFolders": ["F"]], nil)
        XCTAssertEqual(recorder.quitCalls, 1)
        XCTAssertEqual(recorder.adoptionCalls, 1)
    }

    func testSyncToolsAreOfferedAsWrites() throws {
        let tools = NotesPrivateTools.all(defaults: suite())
        let nudge = try XCTUnwrap(tools.first { $0.name == "notes_sync_nudge" })
        XCTAssertEqual(nudge.annotations.readOnlyHint, false)
        XCTAssertEqual(nudge.annotations.destructiveHint, false)
        let push = try XCTUnwrap(tools.first { $0.name == "notes_sync_push" })
        XCTAssertEqual(push.annotations.readOnlyHint, false)
        XCTAssertEqual(push.annotations.destructiveHint, true)
        for tool in [nudge, push] {
            let data = try JSONEncoder().encode(tool.inputSchema)
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], tool.name)
            XCTAssertEqual(schema["type"] as? String, "object", tool.name)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any], tool.name)
            XCTAssertNotNil(properties["timeout"], tool.name)
        }
        let pushData = try JSONEncoder().encode(push.inputSchema)
        let pushSchema = try XCTUnwrap(JSONSerialization.jsonObject(with: pushData) as? [String: Any])
        let pushProperties = try XCTUnwrap(pushSchema["properties"] as? [String: Any])
        XCTAssertNotNil(pushProperties["verifyFolder"])
        XCTAssertNotNil(pushProperties["verifyFolders"])
        XCTAssertNotNil(pushProperties["account"])
        XCTAssertTrue(String(describing: push.description).contains("quits Notes.app"))
        XCTAssertTrue(String(describing: push.description).contains("--verify-folder"))
    }

    func testSyncToolsAreRefusedByTheServiceGateWhileWritesAreOff() async throws {
        let service = privateNotes(writes: false)
        let tools = Dictionary(uniqueKeysWithValues: service.tools.map { ($0.name, $0) })
        for name in ["notes_sync_nudge", "notes_sync_push"] {
            let tool = try XCTUnwrap(tools[name])
            let result = await outcome(tool, ["timeout": .int(30)], in: service)
            XCTAssertEqual(result, "refused", name)
        }
    }

}

/// A note held in memory, which records every change that iMCP asks Notes for.
private actor FakeParagraphEditor: NotesParagraphEditor {
    static let noteID = "11111111-2222-3333-4444-555555555555"

    private var paragraphs: [NotesParagraphLinks.Paragraph]
    private(set) var assigned: [String] = []

    init(_ lines: [(String, String?)]) {
        paragraphs = Self.paragraphs(lines)
    }

    static func paragraphs(_ lines: [(String, String?)]) -> [NotesParagraphLinks.Paragraph] {
        lines.enumerated().map { index, line in
            NotesParagraphLinks.Paragraph(
                index: index,
                text: line.0,
                identifier: line.1,
                identifiers: line.1.map { [$0] } ?? []
            )
        }
    }

    func rewrite(_ lines: [(String, String?)]) {
        paragraphs = Self.paragraphs(lines)
    }

    func note(_ id: String) async throws -> NotesParagraphLinks.Note {
        NotesParagraphLinks.Note(identifier: Self.noteID, title: "Plans", paragraphs: paragraphs)
    }

    func assign(_ identifier: String, to paragraph: NotesParagraphLinks.Paragraph, in note: String) async throws {
        guard paragraphs.indices.contains(paragraph.index), paragraphs[paragraph.index].text == paragraph.text
        else { throw NotesParagraphLinks.failure("paragraph_changed", "The paragraph changed.") }
        paragraphs[paragraph.index].identifier = identifier
        paragraphs[paragraph.index].identifiers = [identifier]
        assigned.append(paragraph.text)
    }
}

/// An editor whose first `note` read blocks until released, so a test can
/// hold a service turn and queue a second caller behind it.
private actor GatedParagraphEditor: NotesParagraphEditor {
    private var paragraphs: [NotesParagraphLinks.Paragraph]
    private(set) var assigned: [String] = []
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ lines: [(String, String?)]) {
        paragraphs = FakeParagraphEditor.paragraphs(lines)
    }

    func note(_ id: String) async throws -> NotesParagraphLinks.Note {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        return NotesParagraphLinks.Note(
            identifier: FakeParagraphEditor.noteID,
            title: "Plans",
            paragraphs: paragraphs
        )
    }

    func assign(_ identifier: String, to paragraph: NotesParagraphLinks.Paragraph, in note: String) async throws {
        paragraphs[paragraph.index].identifier = identifier
        paragraphs[paragraph.index].identifiers = [identifier]
        assigned.append(paragraph.text)
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = gateWaiters
        gateWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor OpenedLinks {
    private(set) var urls: [String] = []
    func add(_ url: URL) { urls.append(url.absoluteString) }
}

final class NotesParagraphLinkTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotesParagraphLinkTests-\(UUID().uuidString)/links.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private func service(_ editor: FakeParagraphEditor, opened: OpenedLinks = OpenedLinks())
        -> NotesParagraphLinkService
    {
        NotesParagraphLinkService(file: file, editor: editor, settle: .zero) { url in
            await opened.add(url)
            return true
        }
    }

    private let first = "AAAAAAAA-0000-0000-0000-000000000001"
    private let shared = "AAAAAAAA-0000-0000-0000-000000000002"

    private var lines: [(String, String?)] {
        [
            ("Plans", first),
            ("Buy paint for the porch", shared),
            ("Call the electrician", shared),
            ("Order lumber", nil),
        ]
    }

    func testACancelledQueuedCreateNeverRunsItsBody() async throws {
        // The first create holds the turn inside the editor; the second queues
        // behind it and is cancelled there. It must throw CancellationError
        // when its turn would have come, without writing (no assign, no record
        // of its own), instead of running after its caller went away.
        let editor = GatedParagraphEditor([
            ("Plans", first),
            ("Order lumber", nil),
        ])
        let service = NotesParagraphLinkService(file: file, editor: editor, settle: .zero) { _ in true }
        let firstTask = Task {
            try await service.create(note: "n", text: "Order lumber", choice: nil, label: nil)
        }
        await editor.waitUntilEntered()
        let secondTask = Task {
            try await service.create(note: "n", text: "Plans", choice: nil, label: nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        secondTask.cancel()
        await editor.release()
        _ = try await firstTask.value
        do {
            _ = try await secondTask.value
            XCTFail("the cancelled create ran")
        } catch is CancellationError {
            // Expected.
        }
        let assigned = await editor.assigned
        XCTAssertEqual(assigned, ["Order lumber"])
        let records = try await service.records()
        XCTAssertEqual(records.count, 1)
    }

    func testOnlyAWholeParagraphLinkIsRead() throws {
        let id = "0F0F0F0F-1111-2222-3333-444444444444"
        XCTAssertEqual(try NotesParagraphLinks.recordID(NotesParagraphLinks.link(for: id)), id)
        XCTAssertEqual(try NotesParagraphLinks.recordID(" \(id.lowercased()) "), id)
        for text in [
            "imcp-notes://link/\(id)?x=1", "imcp-notes://link/\(id)#x", "imcp-notes://other/\(id)",
            "imcp://link/\(id)", "imcp-notes://link/\(id)/more", "imcp-notes://user@link/\(id)",
            "imcp-notes://link:1/\(id)", "imcp-notes://link/", "https://link/\(id)", "",
        ] {
            XCTAssertThrowsError(try NotesParagraphLinks.recordID(text), text)
        }
    }

    func testAParagraphWithItsOwnIdentifierIsLinkedWithoutWriting() async throws {
        let editor = FakeParagraphEditor(lines)
        let opened = OpenedLinks()
        let service = service(editor, opened: opened)
        let made = try await service.create(note: "n", text: "Plans", choice: nil, label: "Top")
        XCTAssertEqual(made.status, .ready)
        let again = try await service.create(note: "n", text: "Plans", choice: nil, label: nil)
        XCTAssertEqual(again.record.id, made.record.id)
        XCTAssertEqual(again.record.label, "Top")
        _ = try await service.open(NotesParagraphLinks.link(for: made.record.id))
        let urls = await opened.urls
        XCTAssertEqual(
            urls,
            ["applenotes://showNote?identifier=\(FakeParagraphEditor.noteID)&paragraphID=\(first)"]
        )
        let writes = await editor.assigned
        XCTAssertTrue(writes.isEmpty)
        let records = try await service.records()
        XCTAssertEqual(records.count, 1)
    }

    func testASharedIdentifierIsReplacedBeforeTheLinkIsGiven() async throws {
        let editor = FakeParagraphEditor(lines)
        let made = try await service(editor).create(note: "n", text: "paint", choice: nil, label: nil)
        XCTAssertEqual(made.status, .repaired)
        XCTAssertNotEqual(made.record.paragraph, shared)
        XCTAssertEqual(made.noteLink?.hasSuffix(made.record.paragraph), true)
        let writes = await editor.assigned
        XCTAssertEqual(writes, ["Buy paint for the porch"])
    }

    func testALinkFollowsItsParagraphAfterItMovesAndLosesItsIdentifier() async throws {
        let editor = FakeParagraphEditor(lines)
        let opened = OpenedLinks()
        let service = service(editor, opened: opened)
        let made = try await service.create(note: "n", text: "electrician", choice: nil, label: nil)
        let link = NotesParagraphLinks.link(for: made.record.id)

        await editor.rewrite([("Plans", first), ("Order lumber", nil), ("Call the electrician", nil)])
        let state = try await service.state(of: link)
        XCTAssertEqual(state.status, .needsRepair)
        XCTAssertNil(state.noteLink)
        var writes = await editor.assigned
        XCTAssertEqual(writes.count, 1, "Reading a link must not write.")
        do {
            _ = try await service.open(link, mayRepair: false)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "writes_disabled")
        }
        writes = await editor.assigned
        XCTAssertEqual(writes.count, 1, "A click can't write while changes are off.")

        let followed = try await service.open(link)
        XCTAssertEqual(followed.status, .repaired)
        writes = await editor.assigned
        XCTAssertEqual(writes, ["Call the electrician", "Call the electrician"])
        let urls = await opened.urls
        XCTAssertEqual(urls.count, 1)
    }

    func testAnEditedParagraphIsFoundByItsIdentifierOrBetweenItsNeighbours() async throws {
        let editor = FakeParagraphEditor(lines)
        let service = service(editor)
        let made = try await service.create(note: "n", text: "electrician", choice: nil, label: nil)
        let link = NotesParagraphLinks.link(for: made.record.id)
        let identifier = made.record.paragraph

        await editor.rewrite([("Plans", first), ("Something else entirely", identifier)])
        let byIdentifier = try await service.repair(link)
        XCTAssertEqual(byIdentifier.status, .ready)
        XCTAssertEqual(byIdentifier.record.text, "Something else entirely")

        // Without the identifier, similar text between both recorded neighbours is the paragraph.
        await editor.rewrite([("Plans", first), ("Something else, entirely", nil)])
        let between = try await service.state(of: link)
        XCTAssertEqual(between.status, .needsRepair)
        // One recorded neighbour isn't enough for text that changed.
        await editor.rewrite([("Other plans", nil), ("Something else, entirely", nil)])
        let oneSide = try await service.state(of: link)
        XCTAssertEqual(oneSide.status, .missing)
    }

    func testEqualCandidatesAndDeletedParagraphsAreNotGuessed() async throws {
        let editor = FakeParagraphEditor(lines)
        let opened = OpenedLinks()
        let service = service(editor, opened: opened)
        let made = try await service.create(note: "n", text: "lumber", choice: nil, label: nil)
        let link = NotesParagraphLinks.link(for: made.record.id)
        let before = await editor.assigned.count

        // Neither copy has a recorded neighbour, so neither is chosen.
        await editor.rewrite([
            ("Order lumber", nil), ("Elsewhere", nil), ("Order lumber", nil), ("The end", nil),
        ])
        let two = try await service.repair(link)
        XCTAssertEqual(two.status, .ambiguous)
        await editor.rewrite([("Plans", first)])
        let gone = try await service.repair(link)
        XCTAssertEqual(gone.status, .missing)
        do {
            _ = try await service.open(link)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "missing")
        }
        let after = await editor.assigned.count
        XCTAssertEqual(after, before)
        let urls = await opened.urls
        XCTAssertTrue(urls.isEmpty)

        let deleted = try await service.delete(link)
        XCTAssertEqual(deleted.status, .deleted)
        let records = try await service.records()
        XCTAssertTrue(records.isEmpty)
    }

    func testTextThatSeveralParagraphsHaveNeedsAChoice() throws {
        let note = NotesParagraphLinks.Note(
            identifier: FakeParagraphEditor.noteID,
            title: nil,
            paragraphs: FakeParagraphEditor.paragraphs([("Milk", nil), ("", nil), ("Milk", nil)])
        )
        XCTAssertThrowsError(try NotesParagraphLinks.paragraph(containing: "Milk", choice: nil, in: note))
        XCTAssertEqual(try NotesParagraphLinks.paragraph(containing: "Milk", choice: 1, in: note).index, 2)
        XCTAssertThrowsError(try NotesParagraphLinks.paragraph(containing: "Milk", choice: 2, in: note))
        XCTAssertThrowsError(try NotesParagraphLinks.paragraph(containing: "Eggs", choice: nil, in: note))
    }

    func testTheToolsAndClicksFollowTheNotesSwitches() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "NotesParagraphLinkTests.\(UUID().uuidString)"))
        defaults.set(false, forKey: NotesPrivate.settingKey)
        let editor = FakeParagraphEditor(lines)
        let tools = NotesParagraphLinkTools.all(defaults: defaults, service: service(editor))
        XCTAssertEqual(tools.map { $0.annotations.readOnlyHint }, [true, false, true])
        func code(_ tool: Tool, _ arguments: [String: Value]) async -> String {
            do {
                _ = try await tool(arguments)
                return "ran"
            } catch {
                return (error as? NotesPrivate.Failure)?.code ?? "\(error)"
            }
        }
        let create: [String: Value] = ["action": "create", "id": "n", "text": "Plans"]
        var result = await code(tools[0], [:])
        XCTAssertEqual(result, "private_disabled")
        XCTAssertNotNil(NotesParagraphLinkTools.clickRefusal(defaults: defaults))
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        result = await code(tools[1], create)
        XCTAssertEqual(result, "writes_disabled")
        XCTAssertNotNil(NotesParagraphLinkTools.clickRefusal(defaults: defaults), "Notes is off.")
        defaults.set(true, forKey: "notesEnabled")
        XCTAssertNil(NotesParagraphLinkTools.clickRefusal(defaults: defaults))
        defaults.set(false, forKey: "isEnabled")
        XCTAssertNotNil(NotesParagraphLinkTools.clickRefusal(defaults: defaults))
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        result = await code(tools[1], create)
        XCTAssertEqual(result, "ran")
        result = await code(tools[0], [:])
        XCTAssertEqual(result, "ran")
    }

    func testTheParagraphLinkStatusAnswersWhilePrivateFeaturesAreOff() async throws {
        // The url-handler diagnostic: it reports why links would not work (private
        // features off, no handler, unreadable records) instead of refusing to run.
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "NotesParagraphLinkTests.\(UUID().uuidString)"))
        defaults.set(false, forKey: NotesPrivate.settingKey)
        let service = service(FakeParagraphEditor(lines))
        let tools = NotesParagraphLinkTools.all(defaults: defaults, service: service) { "com.example.imcp" }
        let status = tools[2]
        XCTAssertEqual(status.name, "notes_paragraph_link_status")
        let off = try await status([:])
        guard case .object(let fields) = off else { return XCTFail("status is not an object") }
        XCTAssertEqual(fields["status"]?.stringValue, "error")
        XCTAssertEqual(fields["available"]?.boolValue, false)
        XCTAssertEqual(fields["scheme"]?.stringValue, "imcp-notes")
        XCTAssertEqual(fields["handlerBundleIdentifier"]?.stringValue, "com.example.imcp")
        XCTAssertEqual(fields["registered"]?.boolValue, true)
        XCTAssertEqual(fields["privateFeaturesEnabled"]?.boolValue, false)
        XCTAssertEqual(fields["records"]?.objectValue?["readable"]?.boolValue, true)
        XCTAssertEqual(fields["records"]?.objectValue?["count"]?.intValue, 0)
        XCTAssertNotNil(fields["clickRefusal"]?.stringValue)

        defaults.set(true, forKey: NotesPrivate.settingKey)
        defaults.set(true, forKey: "notesEnabled")
        defaults.set(true, forKey: "isEnabled")
        let on = try await status([:])
        guard case .object(let onFields) = on else { return XCTFail("status is not an object") }
        XCTAssertEqual(onFields["status"]?.stringValue, "ok")
        XCTAssertEqual(onFields["available"]?.boolValue, true)
        XCTAssertTrue(onFields["clickRefusal"]?.isNull == true)

        // The pure shape: no handler or unreadable records is an error, never a crash.
        let broken = NotesParagraphLinkTools.statusValue(
            handler: nil,
            privateEnabled: true,
            recordsCount: nil,
            recordsError: "corrupt",
            clickRefusal: nil
        )
        guard case .object(let brokenFields) = broken else { return XCTFail("status is not an object") }
        XCTAssertEqual(brokenFields["status"]?.stringValue, "error")
        XCTAssertEqual(brokenFields["registered"]?.boolValue, false)
        XCTAssertTrue(brokenFields["handlerBundleIdentifier"]?.isNull == true)
        XCTAssertEqual(brokenFields["records"]?.objectValue?["readable"]?.boolValue, false)
        XCTAssertEqual(brokenFields["records"]?.objectValue?["error"]?.stringValue, "corrupt")
    }

    func testStatusReportShapesTheDoctorAndCapabilitiesViews() {
        let bridge: [String: Any] = [
            "os": "27.3.0", "storeOpen": true, "notes": 42, "missingSelectors": [String](), "stores": 1,
        ]
        let on = NotesPrivate.statusReport(bridge, privateEnabled: true)
        let store = try? XCTUnwrap(on["store"] as? [String: Any])
        XCTAssertEqual(store?["readable"] as? Bool, true)
        XCTAssertEqual(store?["schemaOk"] as? Bool, true)
        let features = on["features"] as? [String: [String: Any]]
        XCTAssertEqual(features?["coreDeepWrites"]?["available"] as? Bool, true)
        XCTAssertEqual(features?["smartFolders"]?["available"] as? Bool, true)
        XCTAssertEqual(features?["paperAuthoring"]?["available"] as? Bool, true)
        XCTAssertNil(features?["paperAuthoring"]?["reason"])
        XCTAssertEqual(features?["paperSVGAnalysis"]?["available"] as? Bool, true)
        XCTAssertEqual(features?["paperVectorDecode"]?["available"] as? Bool, true)
        XCTAssertNil(features?["paperVectorDecode"]?["reason"])
        XCTAssertEqual(features?["paperRasterRead"]?["available"] as? Bool, false)
        XCTAssertNotNil(features?["paperRasterRead"]?["reason"] as? String)

        let missing = NotesPrivate.statusReport(
            ["storeOpen": true, "missingSelectors": ["ICNote setIsPinned:"]],
            privateEnabled: true
        )
        let missingStore = missing["store"] as? [String: Any]
        XCTAssertEqual(missingStore?["schemaOk"] as? Bool, false)
        let missingFeatures = missing["features"] as? [String: [String: Any]]
        XCTAssertEqual(missingFeatures?["coreDeepWrites"]?["available"] as? Bool, false)

        let off = NotesPrivate.statusReport(bridge, privateEnabled: false)
        let offFeatures = off["features"] as? [String: [String: Any]]
        XCTAssertEqual(offFeatures?["nativeTags"]?["available"] as? Bool, false)
        XCTAssertEqual(offFeatures?["paperVectorDecode"]?["available"] as? Bool, false)
        XCTAssertNotNil(offFeatures?["nativeTags"]?["reason"])
        XCTAssertEqual(offFeatures?["smartFolders"]?["available"] as? Bool, true)
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_status", arguments: [:]))
    }

}

/// Records what the sync tools asked of their stand-in Notes. Pending reads come from a script (the last
/// entry repeats, nil reads as unreadable); the sync logic counts the sleeps it asked for, so the fake
/// clock ends its waits without any real waiting. Nothing here reaches Notes or the Notes app.
private final class SyncFake: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [[String]?]
    var running = true
    var quitCalls = 0
    var launchCalls = 0
    var statusCalls = 0
    /// The folders saved in the stand-in database, for sync-push folder verification.
    var folderRecords: [NotesSyncPush.FolderRecord] = []
    /// What each scripting read answers, in order (the last repeats); nil reads as unavailable.
    var adoptionScript: [NotesSyncPush.AdoptionCounts?] = [.init(flat: 1, nested: 0)]
    var adoptionCalls = 0
    private var _touched: [[String]] = []
    private var _askedAbout: [[String]] = []

    init(script: [[String]?]) { self.script = script }

    var touched: [[String]] { lock.withLock { _touched } }
    var askedAbout: [[String]] { lock.withLock { _askedAbout } }

    func next() -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        guard !script.isEmpty else { return [] }
        return script.count == 1 ? script[0] : script.removeFirst()
    }

    func recordTouch(_ ids: [String]) { lock.withLock { _touched.append(ids) } }
    func recordAsk(_ ids: [String]) { lock.withLock { _askedAbout.append(ids) } }

    func nextAdoption() -> NotesSyncPush.AdoptionCounts? {
        lock.lock()
        defer { lock.unlock() }
        adoptionCalls += 1
        guard !adoptionScript.isEmpty else { return nil }
        return adoptionScript.count == 1 ? adoptionScript[0] : adoptionScript.removeFirst()
    }
}
