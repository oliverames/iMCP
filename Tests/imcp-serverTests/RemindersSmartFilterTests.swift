import Foundation
import XCTest

/// Milestone 6 of the Reminders replacement: the pure smart-list filter validator and evaluator.
/// The stored filter shapes and the evaluation rules follow RemCTL (remctl_smart_lists.py and
/// matches_smart in remctl_workspace.py, commit 7361bbec); the completed, urgent, sections, parent,
/// subtasks, and text conditions are iMCP extensions over the same record.
final class RemindersSmartFilterTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    /// 2026-09-30 at noon in the test calendar, the fixed "now" for every date-relative case.
    private var now: Date {
        calendar.date(from: components(30, 12))!
    }

    private func components(
        _ day: Int,
        _ hour: Int? = nil,
        _ minute: Int = 0,
        month: Int = 9,
        year: Int = 2026
    ) -> DateComponents {
        DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: hour == nil ? nil : minute
        )
    }

    private func record(
        _ mutate: (inout RemindersSmartFilter.Record) -> Void = { _ in }
    ) -> RemindersSmartFilter.Record {
        var record = RemindersSmartFilter.Record(
            id: "R1",
            title: "Buy café beans",
            notes: "from the market",
            completed: false,
            flagged: false,
            urgent: false,
            priority: 0,
            tags: [],
            links: [],
            listID: "L1",
            sectionID: nil,
            parentID: nil,
            hasSubtasks: false,
            due: nil,
            start: nil,
            url: nil,
            isAllDay: false
        )
        mutate(&record)
        return record
    }

    private func matches(
        _ filter: [String: Any],
        _ record: RemindersSmartFilter.Record,
        now: Date? = nil
    ) -> Bool {
        RemindersSmartFilter.evaluate(filter, record: record, now: now ?? self.now, calendar: calendar)
    }

    private func assertValid(_ filters: [(String, [String: Any])]) {
        for (label, filter) in filters {
            XCTAssertNoThrow(try RemindersSmartFilter.validate(filter), label)
        }
    }

    private func assertInvalid(_ cases: [(String, [String: Any], String)]) {
        for (label, filter, fragment) in cases {
            XCTAssertThrowsError(try RemindersSmartFilter.validate(filter), label) { error in
                let failure = error as? RemindersInputError
                XCTAssertEqual(failure?.code, "invalid_filter", label)
                XCTAssertTrue(failure?.message.contains(fragment) == true, "\(label): \(failure?.message ?? "")")
            }
        }
    }

    // MARK: - Validation

    func testValidatorAcceptsTheTagFilterTheAppBuilds() {
        XCTAssertNoThrow(try RemindersSmartFilter.validate(RemindersPrivate.tagFilter(["work", "deep"])))
        assertValid([
            (
                "manual tagFilter shape",
                ["hashtags": ["hashtags": ["operation": "or", "include": ["work"], "exclude": [String]()]]]
            )
        ])
    }

    func testValidatorAcceptsEachConditionKind() {
        assertValid([
            ("flagged", ["flagged": true]),
            ("priorities none", ["priorities": ["none"]]),
            ("priorities several", ["priorities": ["high", "low"]]),
            ("priorities case normalized", ["priorities": ["HIGH"]]),
            ("hashtags any", ["hashtags": ["any": ""]]),
            ("hashtags untagged", ["hashtags": ["untagged": ""]]),
            ("hashtags or", ["hashtags": ["hashtags": ["operation": "or", "include": ["a"], "exclude": ["b"]]]]),
            (
                "hashtags and",
                ["hashtags": ["hashtags": ["operation": "and", "include": ["a"], "exclude": [String]()]]]
            ),
            ("date any", ["date": ["any": ""]]),
            ("date noDate", ["date": ["noDate": ""]]),
            ("date today", ["date": ["today": false]]),
            ("date today with past due", ["date": ["today": true]]),
            ("date onDate stored form", ["date": ["onDate": "15-05-2026"]]),
            ("date onDate ISO form", ["date": ["onDate": "2026-05-15"]]),
            ("date beforeDate", ["date": ["beforeDate": "15-05-2026"]]),
            ("date afterDate", ["date": ["afterDate": "15/05/2026"]]),
            ("date range", ["date": ["dateRange": ["15-05-2026", "16-05-2026"]]]),
            (
                "date relative int magnitude",
                ["date": ["relativeRange": ["direction": "inNext", "magnitude": 3, "units": "day"]]]
            ),
            (
                "date relative string magnitude and plural unit",
                [
                    "date": [
                        "relativeRange": [
                            "direction": "in-past", "magnitude": "2", "units": "Weeks", "includePastDue": true,
                        ]
                    ]
                ]
            ),
            ("time morning", ["time": ["morning": ""]]),
            ("time noTime", ["time": ["noTime": ""]]),
            ("lists include only", ["lists": ["include": ["L1"]]]),
            ("lists include and exclude", ["lists": ["include": ["L1"], "exclude": ["L2"], "operation": "or"]]),
            ("location vehicle", ["location": ["vehicle": "connected"]]),
            (
                "location specific",
                [
                    "location": [
                        "location": [
                            "title": "Home", "latitude": 41.9, "longitude": 12.5, "radius": 100, "proximity": "enter",
                        ]
                    ]
                ]
            ),
            ("completed extension", ["completed": true]),
            ("urgent extension false", ["urgent": false]),
            ("sections extension", ["sections": ["include": ["S1"]]]),
            ("parent extension", ["parent": ["any": ""]]),
            ("subtasks extension", ["subtasks": ["none": ""]]),
            ("text extension", ["text": ["contains": "cafe"]]),
            ("operation or", ["operation": "or", "flagged": true]),
            ("operation and", ["operation": "and", "flagged": true]),
            ("operation all", ["operation": "all", "flagged": true]),
            ("operation any", ["operation": "any", "flagged": true]),
            (
                "compound",
                [
                    "operation": "and", "priorities": ["none"],
                    "lists": ["include": [String](), "exclude": ["ERRANDS"], "operation": "and"],
                ]
            ),
        ])
    }

    func testValidatorRejectsMalformedFilters() {
        assertInvalid([
            ("empty", [:], "empty"),
            ("operation only", ["operation": "or"], "operation"),
            ("unknown condition", ["bogus": true], "Unknown filter condition \"bogus\""),
            ("version key", ["version": 1, "flagged": true], "Unknown filter condition \"version\""),
            ("bad operation", ["operation": "xor", "flagged": true], "operation must be"),
            ("numeric operation", ["operation": 1, "flagged": true], "operation must be"),
            ("flagged false", ["flagged": false], "flagged filter must be true"),
            ("flagged number", ["flagged": 1], "flagged filter must be true"),
            ("flagged string", ["flagged": "true"], "flagged filter must be true"),
            ("flagged nested object", ["flagged": ["flagged": true]], "flagged filter must be true"),
            ("priorities empty", ["priorities": [String]()], "priorities filter must be"),
            ("priorities unknown name", ["priorities": ["urgent"]], "Unsupported priority"),
            ("priorities numbers", ["priorities": [1]], "priorities filter must be"),
            ("priorities not a list", ["priorities": "high"], "priorities filter must be"),
            ("hashtags legacy list", ["hashtags": ["hashtags": ["work"]]], "legacy"),
            (
                "hashtags missing operation", ["hashtags": ["hashtags": ["include": ["work"]]]],
                "hashtags operation must be"
            ),
            (
                "hashtags bad operation", ["hashtags": ["hashtags": ["operation": "xor", "include": ["work"]]]],
                "hashtags operation must be"
            ),
            (
                "hashtags include numbers", ["hashtags": ["hashtags": ["operation": "or", "include": [1]]]],
                "include list must be"
            ),
            ("hashtags any wrong marker", ["hashtags": ["any": true]], "any filter must be exactly"),
            ("hashtags not an object", ["hashtags": "work"], "hashtags filter must be an object"),
            ("date onDate nonsense", ["date": ["onDate": "not-a-date"]], "onDate"),
            ("date onDate impossible", ["date": ["onDate": "2026-13-01"]], "onDate"),
            ("date onDate number", ["date": ["onDate": 20260930]], "onDate"),
            ("date range one end", ["date": ["dateRange": ["30-09-2026"]]], "dateRange"),
            (
                "date range three ends", ["date": ["dateRange": ["29-09-2026", "30-09-2026", "01-10-2026"]]],
                "dateRange"
            ),
            ("date today string", ["date": ["today": "yes"]], "today filter must be"),
            (
                "date relative direction",
                ["date": ["relativeRange": ["direction": "sideways", "magnitude": 3, "units": "day"]]],
                "direction must be"
            ),
            (
                "date relative zero magnitude",
                ["date": ["relativeRange": ["direction": "inNext", "magnitude": 0, "units": "day"]]],
                "magnitude must be"
            ),
            (
                "date relative word magnitude",
                ["date": ["relativeRange": ["direction": "inNext", "magnitude": "three", "units": "day"]]],
                "magnitude must be"
            ),
            (
                "date relative huge magnitude",
                ["date": ["relativeRange": ["direction": "inNext", "magnitude": 10001, "units": "day"]]],
                "magnitude must be"
            ),
            (
                "date relative missing units", ["date": ["relativeRange": ["direction": "inNext", "magnitude": 3]]],
                "units"
            ),
            (
                "date relative bad unit",
                ["date": ["relativeRange": ["direction": "inNext", "magnitude": 3, "units": "fortnight"]]],
                "unit must be"
            ),
            ("time builder spelling", ["time": ["no-time": ""]], "time filter must be exactly"),
            ("time marker not empty", ["time": ["morning": true]], "time filter must be exactly"),
            ("time two keys", ["time": ["morning": "", "night": ""]], "time filter must be exactly"),
            ("lists include not a list", ["lists": ["include": "L1"]], "include list must be"),
            ("lists operation any", ["lists": ["include": ["L1"], "operation": "any"]], "lists operation must be"),
            ("location vehicle unknown", ["location": ["vehicle": "parked"]], "vehicle filter must be"),
            (
                "location missing longitude", ["location": ["location": ["title": "Home", "latitude": 41.9]]],
                "longitude"
            ),
            (
                "location latitude word",
                ["location": ["location": ["title": "Home", "latitude": "north", "longitude": 12.5]]], "latitude"
            ),
            (
                "location latitude out of range",
                ["location": ["location": ["title": "Home", "latitude": 999, "longitude": 12.5]]], "latitude"
            ),
            (
                "location proximity word",
                [
                    "location": [
                        "location": ["title": "Home", "latitude": 41.9, "longitude": 12.5, "proximity": "near"]
                    ]
                ], "proximity must be"
            ),
            (
                "location vehicle and place",
                [
                    "location": [
                        "vehicle": "connected", "location": ["title": "Home", "latitude": 41.9, "longitude": 12.5],
                    ]
                ], "not both"
            ),
            ("completed string", ["completed": "yes"], "completed filter must be"),
            ("urgent number", ["urgent": 1], "urgent filter must be"),
            ("sections include numbers", ["sections": ["include": [1]]], "sections include list must be"),
            ("parent empty include", ["parent": ["include": [String]()]], "parent include"),
            ("parent any wrong marker", ["parent": ["any": true]], "parent filter must be exactly"),
            ("subtasks any wrong marker", ["subtasks": ["any": true]], "subtasks filter must be exactly"),
            ("text blank", ["text": ["contains": " "]], "text filter must be"),
            ("text missing contains", ["text": ["title": "cafe"]], "text filter must be"),
        ])
    }

    func testJSONParsedFiltersValidateAndEvaluate() throws {
        // Real filters reach the validator as JSONSerialization objects, where numbers and booleans
        // arrive as NSNumber; the strict Bool check must still tell them apart.
        let sample =
            #"{"operation":"and","priorities":["none"],"lists":{"include":[],"exclude":["errands"],"operation":"and"}}"#
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(sample.utf8)) as? [String: Any]
        )
        XCTAssertNoThrow(try RemindersSmartFilter.validate(parsed))
        let atWork = record {
            $0.priority = 0; $0.listUUID = "work"
        }
        let atErrands = record {
            $0.priority = 0; $0.listUUID = "errands"
        }
        XCTAssertTrue(matches(parsed, atWork))
        XCTAssertFalse(matches(parsed, atErrands))

        let flaggedNumber = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(#"{"flagged":1}"#.utf8)) as? [String: Any]
        )
        XCTAssertThrowsError(try RemindersSmartFilter.validate(flaggedNumber)) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_filter")
        }
    }

    func testAddedRecordFieldsDefaultWhenBuiltFromTheSketchFields() {
        // The app builds records with exactly the sketch fields; the ported fields must not get in the way.
        let record = RemindersSmartFilter.Record(
            id: "R1",
            title: "Milk",
            notes: nil,
            completed: false,
            flagged: true,
            urgent: false,
            priority: 5,
            tags: [],
            links: [],
            listID: "L1",
            sectionID: nil,
            parentID: nil,
            hasSubtasks: false,
            due: nil,
            start: nil,
            url: nil,
            isAllDay: false
        )
        XCTAssertNil(record.listUUID)
        XCTAssertNil(record.listName)
        XCTAssertNil(record.display)
        XCTAssertTrue(record.alarms.isEmpty)
    }

    // MARK: - Evaluation: the stored families

    func testEmptyFilterMatchesEverythingEvenThoughValidationRefusesIt() {
        XCTAssertTrue(matches([:], record()))
        XCTAssertEqual(
            RemindersSmartFilter.matching([:], records: [record(), record()], now: now, calendar: calendar).count,
            2
        )
    }

    func testFlaggedFilter() {
        XCTAssertTrue(matches(["flagged": true], record { $0.flagged = true }))
        XCTAssertFalse(matches(["flagged": true], record()))
        // RemCTL only ever summarizes flagged:true; the false spelling is unsupported, so it refuses.
        XCTAssertFalse(matches(["flagged": false], record { $0.flagged = false }))
        XCTAssertFalse(matches(["flagged": "true"], record { $0.flagged = true }))
    }

    func testPriorityBands() {
        let expected: [Int: String] = [
            0: "none", 1: "high", 2: "high", 3: "high", 4: "high",
            5: "medium", 6: "low", 7: "low", 8: "low", 9: "low",
        ]
        for (priority, name) in expected.sorted(by: { $0.key < $1.key }) {
            let subject = record { $0.priority = priority }
            XCTAssertTrue(matches(["priorities": [name]], subject), "priority \(priority) as \(name)")
            for other in ["none", "high", "medium", "low"] where other != name {
                XCTAssertFalse(matches(["priorities": [other]], subject), "priority \(priority) is not \(other)")
            }
        }
        // Any of the listed names matches, and the names are read case-insensitively.
        XCTAssertTrue(matches(["priorities": ["HIGH", "low"]], record { $0.priority = 9 }))
        XCTAssertTrue(matches(["priorities": ["HIGH"]], record { $0.priority = 1 }))
    }

    func testTagFilters() {
        func tagFilter(_ include: [String], exclude: [String] = [], operation: String = "or") -> [String: Any] {
            ["hashtags": ["hashtags": ["operation": operation, "include": include, "exclude": exclude]]]
        }
        let withTags = record { $0.tags = ["Work", "café"] }
        XCTAssertTrue(matches(tagFilter(["work"]), withTags))
        XCTAssertTrue(matches(tagFilter(["#WORK"]), withTags))
        XCTAssertTrue(matches(tagFilter(["cafe"]), withTags))
        XCTAssertFalse(matches(tagFilter(["home"]), withTags))
        XCTAssertFalse(matches(tagFilter(["work"]), record()))
        XCTAssertTrue(matches(tagFilter(["work", "cafe"], operation: "and"), withTags))
        XCTAssertFalse(matches(tagFilter(["work", "home"], operation: "and"), withTags))
        XCTAssertFalse(matches(tagFilter(["work"], exclude: ["café"]), withTags))
        XCTAssertTrue(matches(["hashtags": ["any": ""]], withTags))
        XCTAssertFalse(matches(["hashtags": ["any": ""]], record()))
        XCTAssertTrue(matches(["hashtags": ["untagged": ""]], record()))
        XCTAssertFalse(matches(["hashtags": ["untagged": ""]], withTags))
        // An empty include/exclude selection reads as "has any tag" in RemCTL's summarized spec.
        XCTAssertTrue(matches(tagFilter([], operation: "and"), withTags))
        XCTAssertFalse(matches(tagFilter([], operation: "and"), record()))
        XCTAssertTrue(matches(RemindersPrivate.tagFilter(["deep"]), record { $0.tags = ["Deep"] }))
    }

    func testDateFiltersAgainstAFixedNow() {
        func due(_ day: Int, hour: Int? = nil, month: Int = 9) -> RemindersSmartFilter.Record {
            record {
                $0.due = components(day, hour, month: month); $0.isAllDay = hour == nil
            }
        }
        XCTAssertTrue(matches(["date": ["any": ""]], due(30)))
        XCTAssertFalse(matches(["date": ["any": ""]], record()))
        XCTAssertTrue(matches(["date": ["noDate": ""]], record()))
        XCTAssertFalse(matches(["date": ["noDate": ""]], due(30)))

        XCTAssertTrue(matches(["date": ["today": false]], due(30)))
        XCTAssertTrue(matches(["date": ["today": false]], due(30, hour: 9)))
        XCTAssertFalse(matches(["date": ["today": false]], due(29)))
        XCTAssertFalse(matches(["date": ["today": false]], due(1, month: 10)))
        XCTAssertTrue(matches(["date": ["today": true]], due(29)))
        XCTAssertFalse(matches(["date": ["today": true]], due(1, month: 10)))
        XCTAssertFalse(matches(["date": ["today": true]], record()))

        XCTAssertTrue(matches(["date": ["onDate": "30-09-2026"]], due(30)))
        XCTAssertTrue(matches(["date": ["onDate": "2026-09-30"]], due(30)))
        XCTAssertFalse(matches(["date": ["onDate": "29-09-2026"]], due(30)))
        XCTAssertTrue(matches(["date": ["beforeDate": "01-10-2026"]], due(30)))
        XCTAssertFalse(matches(["date": ["beforeDate": "30-09-2026"]], due(30)))
        XCTAssertTrue(matches(["date": ["afterDate": "29-09-2026"]], due(30)))
        XCTAssertFalse(matches(["date": ["afterDate": "30-09-2026"]], due(30)))

        XCTAssertTrue(matches(["date": ["dateRange": ["29-09-2026", "30-09-2026"]]], due(29)))
        XCTAssertTrue(matches(["date": ["dateRange": ["29-09-2026", "30-09-2026"]]], due(30)))
        XCTAssertFalse(matches(["date": ["dateRange": ["29-09-2026", "30-09-2026"]]], due(1, month: 10)))
        XCTAssertFalse(matches(["date": ["dateRange": ["01-10-2026", "29-09-2026"]]], due(30)))

        // The shown date wins over the due date, as RemCTL reads displayDate before dueDate.
        let shownTomorrow = record {
            $0.due = components(29, 9); $0.display = components(30, 21)
        }
        XCTAssertTrue(matches(["date": ["today": false]], shownTomorrow))
        XCTAssertFalse(matches(["date": ["onDate": "29-09-2026"]], shownTomorrow))
    }

    func testRelativeDateFilters() {
        func relative(_ direction: String, _ magnitude: Any, _ units: String, pastDue: Bool? = nil) -> [String: Any] {
            var range: [String: Any] = ["direction": direction, "magnitude": magnitude, "units": units]
            if let pastDue { range["includePastDue"] = pastDue }
            return ["date": ["relativeRange": range]]
        }
        func due(_ day: Int, hour: Int? = nil, month: Int = 9, year: Int = 2026) -> RemindersSmartFilter.Record {
            record {
                $0.due = components(day, hour, month: month, year: year); $0.isAllDay = hour == nil
            }
        }
        XCTAssertTrue(matches(relative("inNext", 3, "day"), due(3, month: 10)))
        XCTAssertTrue(matches(relative("inNext", 3, "day"), due(30)))
        XCTAssertFalse(matches(relative("inNext", 3, "day"), due(4)))
        XCTAssertFalse(matches(relative("inNext", 3, "day"), due(29)))
        XCTAssertTrue(matches(relative("inNext", 3, "day", pastDue: true), due(29)))
        XCTAssertFalse(matches(relative("inNext", 3, "day", pastDue: true), due(4, month: 10)))
        XCTAssertTrue(matches(relative("inPast", "7", "day"), due(23)))
        XCTAssertTrue(matches(relative("inPast", 7, "day"), due(30)))
        XCTAssertFalse(matches(relative("inPast", 7, "day"), due(22)))
        XCTAssertFalse(matches(relative("inPast", 7, "day"), due(1)))
        XCTAssertTrue(matches(relative("inNext", 1, "week"), due(7, month: 10)))
        XCTAssertFalse(matches(relative("inNext", 1, "week"), due(8)))
        XCTAssertTrue(matches(relative("inNext", 1, "month"), due(30, month: 10)))
        XCTAssertFalse(matches(relative("inNext", 1, "month"), due(31, month: 10)))
        XCTAssertTrue(matches(relative("inNext", 1, "year"), due(30, month: 9, year: 2027)))
        XCTAssertFalse(matches(relative("inNext", 1, "year"), due(1, month: 10, year: 2027)))

        // Month arithmetic clamps to the month's last day, as RemCTL's replace does: 31 Mar back a month
        // lands on 28 Feb in a non-leap year.
        let marchEnd = calendar.date(from: components(31, 12, month: 3))!
        let february = record {
            $0.due = components(28, month: 2); $0.isAllDay = true
        }
        let februaryBefore = record {
            $0.due = components(27, month: 2); $0.isAllDay = true
        }
        XCTAssertTrue(matches(relative("inPast", 1, "month"), february, now: marchEnd))
        XCTAssertFalse(matches(relative("inPast", 1, "month"), februaryBefore, now: marchEnd))

        // Hour and minute windows compare instants against now, and never match an all-day reminder.
        XCTAssertTrue(matches(relative("inNext", 2, "hour"), due(30, hour: 13)))
        XCTAssertFalse(matches(relative("inNext", 2, "hour"), due(30, hour: 15)))
        XCTAssertFalse(matches(relative("inNext", 2, "hour"), due(30)))
        XCTAssertFalse(matches(relative("inNext", 2, "hour"), record()))
        XCTAssertTrue(matches(relative("inPast", 2, "hour"), due(30, hour: 11)))
        XCTAssertFalse(matches(relative("inPast", 2, "hour"), due(30, hour: 9)))
        XCTAssertTrue(matches(relative("inNext", 90, "minute"), due(30, hour: 13)))
        XCTAssertTrue(matches(relative("inNext", 2, "hour", pastDue: true), due(29, hour: 9)))
    }

    func testTimeFilters() {
        func at(_ hour: Int?) -> RemindersSmartFilter.Record {
            record {
                $0.due = components(30, hour); $0.isAllDay = hour == nil
            }
        }
        let cases: [(Int, String)] = [
            (5, "night"), (6, "morning"), (11, "morning"), (12, "afternoon"),
            (17, "afternoon"), (18, "evening"), (23, "evening"), (0, "night"),
        ]
        for (hour, kind) in cases {
            XCTAssertTrue(matches(["time": [kind: ""]], at(hour)), "\(hour) is \(kind)")
            XCTAssertFalse(matches(["time": ["morning": ""]], at(hour)) && kind != "morning", "\(hour) is not morning")
        }
        XCTAssertTrue(matches(["time": ["noTime": ""]], at(nil)))
        XCTAssertTrue(matches(["time": ["noTime": ""]], record()))
        XCTAssertFalse(matches(["time": ["noTime": ""]], at(9)))
        XCTAssertFalse(matches(["time": ["morning": ""]], at(nil)))
        XCTAssertFalse(matches(["time": ["morning": ""]], record()))
    }

    func testListFilters() {
        let subject = record {
            $0.listID = "L1"; $0.listUUID = "U1"; $0.listName = "Work"
        }
        XCTAssertTrue(matches(["lists": ["include": ["L1"]]], subject))
        XCTAssertTrue(matches(["lists": ["include": ["U1"]]], subject))
        XCTAssertTrue(matches(["lists": ["include": ["Work"]]], subject))
        XCTAssertTrue(matches(["lists": ["include": ["work"]]], subject))
        XCTAssertTrue(matches(["lists": ["include": ["l1", "u1"]]], subject))
        XCTAssertFalse(matches(["lists": ["include": ["Other"]]], subject))
        XCTAssertFalse(matches(["lists": ["include": ["L1"], "exclude": ["U1"]]], subject))
        XCTAssertTrue(matches(["lists": ["include": [String](), "exclude": ["Other"]]], subject))
        XCTAssertFalse(matches(["lists": ["include": [String](), "exclude": ["Work"]]], subject))
        let elsewhere = record {
            $0.listID = "L2"; $0.listUUID = nil; $0.listName = nil
        }
        XCTAssertTrue(matches(["lists": ["include": [String](), "exclude": ["L1"]]], elsewhere))
    }

    func testLocationFilters() {
        let arrivingHome: [String: Any] = [
            "location": [
                "location": ["title": "Home", "latitude": 41.9, "longitude": 12.5, "radius": 100, "proximity": "enter"]
            ]
        ]
        func alarmed(_ latitude: Double?, _ longitude: Double?, _ proximity: String?) -> RemindersSmartFilter.Record {
            record {
                $0.alarms = [
                    RemindersSmartFilter.LocationAlarm(latitude: latitude, longitude: longitude, proximity: proximity)
                ]
            }
        }
        XCTAssertTrue(matches(arrivingHome, alarmed(41.9, 12.5, "arriving")))
        XCTAssertTrue(matches(arrivingHome, alarmed(41.9 + 0.000001, 12.5, "arriving")))
        XCTAssertTrue(matches(arrivingHome, alarmed(41.9, 12.5, "enter")))
        XCTAssertFalse(matches(arrivingHome, alarmed(41.91, 12.5, "arriving")))
        XCTAssertFalse(matches(arrivingHome, alarmed(41.9, 12.5, "leaving")))
        XCTAssertFalse(matches(arrivingHome, alarmed(nil, 12.5, "arriving")))
        XCTAssertFalse(matches(arrivingHome, record()))

        let leavingHome: [String: Any] = [
            "location": ["location": ["title": "Home", "latitude": 41.9, "longitude": 12.5, "proximity": "leave"]]
        ]
        XCTAssertTrue(matches(leavingHome, alarmed(41.9, 12.5, "leaving")))
        XCTAssertFalse(matches(leavingHome, alarmed(41.9, 12.5, "arriving")))

        // A car-trigger filter is valid to store but this evaluator cannot apply it, as in RemCTL.
        XCTAssertFalse(matches(["location": ["vehicle": "connected"]], alarmed(41.9, 12.5, "arriving")))
        XCTAssertFalse(matches(["location": ["vehicle": "disconnected"]], record()))
    }

    func testOperationCombination() {
        let flaggedHigh = record {
            $0.flagged = true; $0.priority = 1
        }
        XCTAssertTrue(matches(["flagged": true, "priorities": ["high"]], flaggedHigh))
        XCTAssertFalse(matches(["flagged": true, "priorities": ["low"]], flaggedHigh))
        XCTAssertTrue(matches(["operation": "and", "flagged": true, "priorities": ["high"]], flaggedHigh))
        XCTAssertTrue(matches(["operation": "or", "flagged": true, "priorities": ["low"]], flaggedHigh))
        XCTAssertFalse(matches(["operation": "or", "flagged": true, "priorities": ["low"]], record()))
        // Both "or" and "any" match when any condition holds, agreeing with validate().
        XCTAssertTrue(matches(["operation": "any", "flagged": true, "priorities": ["low"]], flaggedHigh))
        XCTAssertFalse(matches(["operation": "any", "flagged": true, "priorities": ["low"]], record()))
        // An undecodable condition refuses the whole filter rather than being skipped.
        XCTAssertFalse(matches(["flagged": true, "bogus": true], record { $0.flagged = true }))
        XCTAssertFalse(matches(["operation": "or", "flagged": true, "priorities": ["urgent"]], flaggedHigh))
    }

    // MARK: - Evaluation: the extension families

    func testCompletedAndUrgentExtensions() {
        XCTAssertTrue(matches(["completed": true], record { $0.completed = true }))
        XCTAssertFalse(matches(["completed": true], record()))
        XCTAssertTrue(matches(["completed": false], record()))
        XCTAssertTrue(matches(["urgent": true], record { $0.urgent = true }))
        XCTAssertFalse(matches(["urgent": true], record()))
        XCTAssertTrue(matches(["urgent": false], record()))
    }

    func testSectionParentAndSubtaskExtensions() {
        let sectioned = record { $0.sectionID = "S1" }
        XCTAssertTrue(matches(["sections": ["include": ["S1"]]], sectioned))
        XCTAssertTrue(matches(["sections": ["include": ["s1"]]], sectioned))
        XCTAssertFalse(matches(["sections": ["include": ["S2"]]], sectioned))
        XCTAssertFalse(matches(["sections": ["include": ["S1"], "exclude": ["S1"]]], sectioned))
        XCTAssertTrue(matches(["sections": ["exclude": ["S1"]]], record()))
        XCTAssertFalse(matches(["sections": ["include": ["S1"]]], record()))

        let child = record { $0.parentID = "P1" }
        XCTAssertTrue(matches(["parent": ["any": ""]], child))
        XCTAssertFalse(matches(["parent": ["any": ""]], record()))
        XCTAssertTrue(matches(["parent": ["none": ""]], record()))
        XCTAssertFalse(matches(["parent": ["none": ""]], child))
        XCTAssertTrue(matches(["parent": ["include": ["p1"]]], child))
        XCTAssertFalse(matches(["parent": ["include": ["P2"]]], child))

        XCTAssertTrue(matches(["subtasks": ["any": ""]], record { $0.hasSubtasks = true }))
        XCTAssertFalse(matches(["subtasks": ["any": ""]], record()))
        XCTAssertTrue(matches(["subtasks": ["none": ""]], record()))
        XCTAssertFalse(matches(["subtasks": ["none": ""]], record { $0.hasSubtasks = true }))
    }

    func testTextExtensionFoldsCaseAndDiacritics() {
        let subject = record {
            $0.title = "Buy Café beans"
            $0.notes = "From the MARKET"
            $0.url = "https://example.com/cafe"
            $0.links = ["https://other.example/team"]
        }
        XCTAssertTrue(matches(["text": ["contains": "cafe"]], subject))
        XCTAssertTrue(matches(["text": ["contains": "CAFÉ"]], subject))
        XCTAssertTrue(matches(["text": ["contains": "market"]], subject))
        XCTAssertTrue(matches(["text": ["contains": "example.com/cafe"]], subject))
        XCTAssertTrue(matches(["text": ["contains": "other.example"]], subject))
        XCTAssertFalse(matches(["text": ["contains": "bakery"]], subject))
        XCTAssertFalse(
            matches(
                ["text": ["contains": "cafe"]],
                record {
                    $0.title = "Tea"; $0.notes = nil
                }
            )
        )
    }

    // MARK: - Matching

    func testMatchingKeepsOrderAndRefusesUnsupportedFilters() {
        let flaggedHigh = record {
            $0.id = "a"; $0.flagged = true; $0.priority = 1
        }
        let flaggedLow = record {
            $0.id = "b"; $0.flagged = true; $0.priority = 9
        }
        let plainHigh = record {
            $0.id = "c"; $0.priority = 1
        }
        let all = [flaggedHigh, flaggedLow, plainHigh]
        XCTAssertEqual(
            RemindersSmartFilter.matching(
                ["flagged": true, "priorities": ["high"]],
                records: all,
                now: now,
                calendar: calendar
            ).map(\.id),
            ["a"]
        )
        XCTAssertEqual(
            RemindersSmartFilter.matching(
                ["operation": "or", "priorities": ["high"]],
                records: all,
                now: now,
                calendar: calendar
            ).map(\.id),
            ["a", "c"]
        )
        XCTAssertEqual(RemindersSmartFilter.matching(["bogus": true], records: all, now: now, calendar: calendar), [])
        XCTAssertEqual(
            RemindersSmartFilter.matching(
                ["location": ["vehicle": "connected"]],
                records: all,
                now: now,
                calendar: calendar
            ),
            []
        )
    }
}
