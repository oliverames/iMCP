import Foundation
import MCP
import XCTest

/// Milestone 2 of the plan to replace the Reminders engine: one complete record, the views, and the flagged and
/// urgent tools. Nothing here reads or changes real reminders: ReminderKit is a closure that each test supplies.
final class RemindersRecordTests: XCTestCase {
    private let id1 = "9BBB98FB-F474-42DA-AAF4-B218529853CB"
    private let id2 = "26B00663-4A16-4CCC-BE92-7FA940B5F67C"

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private func components(_ day: Int, _ hour: Int? = nil, _ minute: Int = 0) -> DateComponents {
        DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: 2026,
            month: 12,
            day: day,
            hour: hour,
            minute: hour == nil ? nil : minute
        )
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: components(day, hour, minute))!
    }

    private final class Calls: @unchecked Sendable {
        var requests: [RemindersPrivate.Request] = []
    }

    private func defaults(private enabled: Bool = true) throws -> UserDefaults {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersRecordTests.\(UUID().uuidString)"))
        defaults.set(enabled, forKey: RemindersPrivate.settingKey)
        return defaults
    }

    // MARK: - Where a reminder is shown

    func testATimedReminderIsShownAtItsAlarmWhenThatIsNotItsDueTime() {
        let shown = RemindersRecord.displayComponents(
            due: components(8, 9),
            absoluteAlarms: [date(8, 15), date(8, 12)],
            calendar: calendar
        )
        XCTAssertEqual(shown?.hour, 12)
        XCTAssertEqual(shown?.day, 8)
    }

    func testAnAlarmAtTheDueTimeOrNoAlarmLeavesTheDueDateAlone() {
        XCTAssertNil(
            RemindersRecord.displayComponents(
                due: components(8, 9),
                absoluteAlarms: [date(8, 9), date(8, 15)],
                calendar: calendar
            )
        )
        XCTAssertNil(RemindersRecord.displayComponents(due: components(8, 9), absoluteAlarms: [], calendar: calendar))
        XCTAssertNil(RemindersRecord.displayComponents(due: nil, absoluteAlarms: [date(8, 9)], calendar: calendar))
    }

    func testAnAllDayReminderIsNeverMovedByAnAlarm() {
        XCTAssertNil(
            RemindersRecord.displayComponents(due: components(8), absoluteAlarms: [date(9, 9)], calendar: calendar)
        )
    }

    func testTheViewsPlaceAReminderAtItsDisplayDate() {
        // Due yesterday at 9, shown tomorrow at 15: today and overdue skip it, upcoming has it.
        let now = date(8, 12)
        let shown = RemindersRecord.shown(
            due: components(7, 9),
            absoluteAlarms: [date(9, 15)],
            calendar: calendar
        )
        XCTAssertFalse(RemindersQuery.Views.isOverdue(shown, now: now, calendar: calendar))
        XCTAssertFalse(RemindersQuery.Views.isDueToday(shown, now: now, calendar: calendar))
        XCTAssertTrue(RemindersQuery.Views.isUpcoming(shown, days: 1, now: now, calendar: calendar))
        // Without the alarm the same reminder is overdue, as before.
        let plain = RemindersRecord.shown(due: components(7, 9), absoluteAlarms: [], calendar: calendar)
        XCTAssertTrue(RemindersQuery.Views.isOverdue(plain, now: now, calendar: calendar))
    }

    func testTheViewsSortByWhereEachIsShownThenByIdentifier() {
        let rows: [(DateComponents?, String)] = [
            (nil, "a"), (components(9, 8), "c"), (components(8, 17), "b"), (components(9, 8), "b"),
        ]
        let sorted = rows.sorted {
            RemindersRecord.viewOrder(($0.0, $0.1), ($1.0, $1.1), calendar: calendar)
        }
        XCTAssertEqual(sorted.map(\.1), ["b", "b", "c", "a"])
        XCTAssertEqual(sorted.map { $0.0?.day }, [8, 9, 9, nil])
    }

    func testFlaggedAndUrgentGoByDueDateWithTheUndatedLast() {
        let rows: [(DateComponents?, String)] = [(nil, "a"), (components(10), "z"), (components(9, 8), "m")]
        let sorted = rows.sorted {
            RemindersRecord.flaggedOrder(($0.0, $0.1), ($1.0, $1.1), calendar: calendar)
        }
        XCTAssertEqual(sorted.map(\.1), ["m", "z", "a"])
    }

    // MARK: - The complete record

    func testDetailsReadTheBridgeRecordAndSkipAReminderItCouldNotFetch() {
        let reply: [String: Any] = [
            "records": [
                [
                    "id": id1, "found": true, "tags": ["home", "errand"], "links": ["https://example.com/a"],
                    "flagged": true, "urgent": false, "parentId": id2,
                    "section": ["id": "S1", "name": "Soon"], "subtaskIds": [id2],
                ],
                ["id": id2, "found": false],
            ]
        ]
        let rows = RemindersRecord.detailsByID(reply)
        XCTAssertEqual(rows.count, 1)
        let details = rows[id1.lowercased()]
        XCTAssertEqual(details?.tags, ["home", "errand"])
        XCTAssertEqual(details?.links, ["https://example.com/a"])
        XCTAssertEqual(details?.flagged, true)
        XCTAssertEqual(details?.parentId, id2)
        XCTAssertEqual(details?.section, RemindersRecord.Section(id: "S1", name: "Soon"))
        XCTAssertEqual(details?.subtaskIds, [id2])
    }

    func testTheMergedRecordCarriesEveryPrivateField() throws {
        let base: Value = .object(["identifier": .string(id1), "title": .string("Pay rent")])
        var details = RemindersRecord.Details()
        details.tags = ["bills"]
        details.links = ["https://example.com"]
        details.flagged = true
        details.urgent = true
        details.parentId = id2
        details.section = .init(id: "S1", name: "Monthly")
        details.subtaskIds = ["x", "y"]
        let child: Value = .object(["identifier": .string("x")])
        let merged = RemindersService.merged(base, with: details, subtasks: [child])
        guard case .object(let fields) = merged else { return XCTFail("not an object") }
        XCTAssertEqual(fields["title"], .string("Pay rent"))
        XCTAssertEqual(fields["tags"], .array([.string("bills")]))
        XCTAssertEqual(fields["links"], .array([.string("https://example.com")]))
        XCTAssertEqual(fields["flagged"], .bool(true))
        XCTAssertEqual(fields["urgent"], .bool(true))
        XCTAssertEqual(fields["isSubtask"], .bool(true))
        XCTAssertEqual(fields["parentId"], .string(id2))
        XCTAssertEqual(fields["parentDeepLink"], .string("x-apple-reminderkit://REMCDReminder/\(id2)"))
        XCTAssertEqual(fields["section"], .object(["id": .string("S1"), "name": .string("Monthly")]))
        XCTAssertEqual(fields["subtaskCount"], .int(2))
        XCTAssertEqual(fields["subtasks"], .array([child]))
    }

    func testAPlainReminderGetsTheFlagsButNoEmptyTagsOrLinks() throws {
        let merged = RemindersService.merged(
            .object(["identifier": .string(id1)]),
            with: RemindersRecord.Details(subtaskIds: [])
        )
        guard case .object(let fields) = merged else { return XCTFail("not an object") }
        XCTAssertNil(fields["tags"])
        XCTAssertNil(fields["links"])
        XCTAssertNil(fields["section"])
        XCTAssertNil(fields["parentId"])
        XCTAssertNil(fields["subtasks"])
        XCTAssertEqual(fields["flagged"], .bool(false))
        XCTAssertEqual(fields["isSubtask"], .bool(false))
        XCTAssertEqual(fields["subtaskCount"], .int(0))
        // Without ReminderKit's answer the record is left as EventKit gave it.
        XCTAssertEqual(RemindersService.merged(.object(["a": .int(1)]), with: nil), .object(["a": .int(1)]))
    }

    func testTheNoteSaysWhyAResultLacksThePrivateFields() {
        let result: Value = .object(["count": .int(0)])
        XCTAssertEqual(RemindersService.withNote(result, nil), result)
        guard case .object(let fields) = RemindersService.withNote(result, "why") else {
            return XCTFail("not an object")
        }
        XCTAssertEqual(fields["privateNote"], .string("why"))
    }

    // MARK: - Reading through the bridge

    func testDetailsAskTheBridgeInBatchesAndKeepEveryAnswer() async throws {
        let calls = Calls()
        let ids = (0 ..< 250).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        let result = await RemindersPrivate.details(
            ids: ids,
            defaults: try defaults(),
            performer: { request in
                calls.requests.append(request)
                let asked = (request.args["ids"] as? [String]) ?? []
                return ["records": asked.map { ["id": $0, "found": true, "tags": ["t"]] }]
            }
        )
        XCTAssertNil(result.note)
        XCTAssertEqual(result.rows?.count, 250)
        XCTAssertEqual(calls.requests.map(\.action), Array(repeating: RemindersPrivate.recordsAction, count: 3))
        XCTAssertEqual(calls.requests.map { ($0.args["ids"] as? [String])?.count }, [100, 100, 50])
    }

    func testDetailsLeaveTheBridgeAloneWhileThePrivateFeaturesAreOff() async throws {
        let calls = Calls()
        let result = await RemindersPrivate.details(
            ids: [id1],
            defaults: try defaults(private: false),
            performer: { request in
                calls.requests.append(request)
                return [:]
            }
        )
        XCTAssertNil(result.rows)
        XCTAssertEqual(result.note, RemindersRecord.privateOffNote)
        XCTAssertTrue(calls.requests.isEmpty)
    }

    func testAFailedBridgeReadKeepsTheReminderAndSaysWhy() async throws {
        let result = await RemindersPrivate.details(
            ids: [id1],
            defaults: try defaults(),
            performer: { _ in throw RemindersInputError(code: "reminderkit_changed", message: "A selector is gone.") }
        )
        XCTAssertNil(result.rows)
        XCTAssertEqual(result.note, "A selector is gone. (reminderkit_changed)")
    }

    func testFlaggedAndUrgentRefuseWhileThePrivateFeaturesAreOff() async throws {
        let off = try defaults(private: false)
        for urgent in [false, true] {
            do {
                _ = try await RemindersPrivate.flaggedIDs(
                    urgent: urgent,
                    defaults: off,
                    performer: { _ in
                        XCTFail("the bridge was called"); return [:]
                    }
                )
                XCTFail("expected a refusal")
            } catch let error as RemindersInputError {
                XCTAssertEqual(error.code, "private_disabled")
                XCTAssertTrue(error.message.contains("Private Reminders features"), error.message)
            }
        }
    }

    func testFlaggedAndUrgentAskTheBridgeForTheirKind() async throws {
        let calls = Calls()
        let on = try defaults()
        for urgent in [false, true] {
            let ids = try await RemindersPrivate.flaggedIDs(
                urgent: urgent,
                defaults: on,
                performer: { request in
                    calls.requests.append(request)
                    return ["ids": [self.id1, self.id2]]
                }
            )
            XCTAssertEqual(ids, [id1, id2])
        }
        XCTAssertEqual(calls.requests.map(\.action), [RemindersPrivate.flaggedAction, RemindersPrivate.flaggedAction])
        XCTAssertEqual(calls.requests.compactMap { $0.args["kind"] as? String }, ["flagged", "urgent"])
    }

    func testLinkSearchReadsTheIndexOnlyWhilePrivateIsOnAndMatchesFolded() async throws {
        let calls = Calls()
        let reply: [String: Any] = ["links": [id1: ["https://Example.com/Café"], id2: ["https://other.org"]]]
        let found = await RemindersPrivate.linkMatches(
            query: "cafe",
            listIDs: ["L1"],
            defaults: try defaults(),
            performer: { request in
                calls.requests.append(request)
                return reply
            }
        )
        XCTAssertEqual(found, [id1.lowercased()])
        XCTAssertEqual(calls.requests.first?.args["list_ids"] as? [String], ["L1"])
        let off = await RemindersPrivate.linkMatches(
            query: "cafe",
            listIDs: ["L1"],
            defaults: try defaults(private: false),
            performer: { _ in
                XCTFail("the bridge was called"); return [:]
            }
        )
        XCTAssertTrue(off.isEmpty)
    }

    // MARK: - Tools and tags

    func testFlaggedAndUrgentArePrivateReadOnlyToolsWithoutArguments() throws {
        for (name, kind) in [("reminders_flagged", "flagged"), ("reminders_urgent", "urgent")] {
            XCTAssertTrue(RemindersPrivate.toolNames.contains(name))
            XCTAssertFalse(RemindersPrivate.isWrite(tool: name, arguments: [:]))
            let request = try RemindersPrivate.request(tool: name, arguments: [:])
            XCTAssertEqual(request.action, RemindersPrivate.flaggedAction)
            XCTAssertEqual(request.args["kind"] as? String, kind)
            XCTAssertThrowsError(try RemindersPrivate.request(tool: name, arguments: ["list": "x"]))
            XCTAssertNil(RemindersPrivate.governingSwitch(tool: name, arguments: [:]))
        }
        let tools = RemindersService().tools.filter { ["reminders_flagged", "reminders_urgent"].contains($0.name) }
        XCTAssertEqual(tools.count, 2)
        XCTAssertTrue(tools.allSatisfy { $0.annotations.readOnlyHint == true })
    }

    func testTagsListWithoutAListIsAccountWide() throws {
        XCTAssertEqual(
            try RemindersPrivate.request(tool: "reminders_tags", arguments: ["action": "list"]).action,
            RemindersPrivate.accountTagsAction
        )
        XCTAssertEqual(
            try RemindersPrivate.request(tool: "reminders_tags", arguments: ["action": "list", "list": "Work"]).action,
            "tags.list"
        )
    }

    func testAccountTagsTotalAcrossListsAndMergeCase() {
        let reply: [String: Any] = [
            "lists": [
                [
                    "id": "L1", "name": "Home",
                    "tags": [["tag": "Errand", "reminders": 2], ["tag": "bills", "reminders": 1]],
                ],
                ["id": "L2", "name": "Work", "tags": [["tag": "errand", "reminders": 3]]],
            ]
        ]
        let out = RemindersRecord.accountTags(reply)
        XCTAssertEqual(out["count"] as? Int, 2)
        let rows = out["tags"] as? [[String: Any]]
        XCTAssertEqual(rows?.map { $0["tag"] as? String }, ["bills", "Errand"])
        XCTAssertEqual(rows?.last?["reminders"] as? Int, 5)
        XCTAssertEqual(rows?.last?["lists"] as? Int, 2)
    }

    func testAccountTagsLeaveOutAListThatIsNotShared() async throws {
        let defaults = try defaults()
        var store = CalendarSelectionStore.reminderLists
        store.defaults = defaults
        store.selection = CalendarSelection(showsNewCalendars: false, selected: ["L1"])
        let result = try await RemindersPrivate.run(
            tool: "reminders_tags",
            arguments: ["action": "list"],
            defaults: defaults,
            performer: { _ in
                [
                    "lists": [
                        ["id": "L1", "name": "Home", "tags": [["tag": "a", "reminders": 1]]],
                        ["id": "L2", "name": "Secret", "tags": [["tag": "hidden", "reminders": 9]]],
                    ]
                ]
            },
            listGate: ReminderListGate(
                selection: store.selection,
                canCheck: true,
                lists: { [] },
                listOfReminder: { _ in nil }
            )
        )
        let rows = result["tags"] as? [[String: Any]]
        XCTAssertEqual(rows?.map { $0["tag"] as? String }, ["a"])
    }

    // MARK: - The engine's views

    private func manifest() throws -> EngineSpec {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Scripts/reminders-engine.json"))
        return try JSONDecoder().decode(EngineSpec.self, from: data)
    }

    func testTheEngineViewsAreHiddenOnlyWhileTheirNativeReplacementCanAnswer() throws {
        let spec = try manifest()
        XCTAssertEqual(spec.publicName("flagged"), "reminders_flagged_numbered")
        XCTAssertEqual(spec.formerNames?["remctl_flagged"], "reminders_flagged_numbered")
        let covered = try XCTUnwrap(spec.covered)
        let views = ["today", "upcoming", "overdue", "flagged"].map { "reminders_\($0)_numbered" }
        // Stage A only: none of them is retired, because the daily_review and plan_week prompts call them.
        XCTAssertTrue(Set(spec.retired?.map(\.tool) ?? []).isDisjoint(with: views))
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersRecordTests.\(UUID().uuidString)"))
        var surface = EngineSurface()
        surface.covered = covered
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        let catalog = EngineCatalog(bundled: ["reminders"], defaults: defaults)
        let offered = Set(covered.flatMap(\.by))
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        let on = catalog.coveredTools(by: RemindersPrivate.coveringTools(among: offered, defaults: defaults))
        XCTAssertTrue(Set(views).isSubset(of: on))
        // With the private features off the engine's views come back, because they carry tags and flags.
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        let off = catalog.coveredTools(by: RemindersPrivate.coveringTools(among: offered, defaults: defaults))
        XCTAssertTrue(Set(views).isDisjoint(with: off))
        // The prompts still find the tools that they name.
        XCTAssertEqual(spec.offers?.prompts?["daily_review"], ["reminders_today_numbered"])
    }
}
