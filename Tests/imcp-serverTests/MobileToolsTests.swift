import XCTest

final class MobileToolsTests: XCTestCase {
    private let backend = MobileToolRecorder()

    func testForwardingPreservesToolNameAndArguments() async throws {
        let tools = MobileTools.all(backend: backend)
        for tool in tools {
            let arguments: [String: Value] = ["probe": .string(tool.name)]
            let value = try await tool.callAsFunction(arguments)
            XCTAssertEqual(value, .object(arguments))
        }
        let calls = await backend.names
        XCTAssertEqual(calls, tools.map(\.name))
        XCTAssertEqual(
            Set(calls),
            [
                "health_fetch", "health_statistics", "workouts_fetch", "clinical_records_fetch",
                "alarms_list", "alarms_create", "timers_create", "alarms_cancel",
                "device_status", "device_motion_activity", "device_location",
                "contacts_search", "contacts_list", "contacts_update", "contacts_create",
                "location_current", "location_geocode", "location_reverse-geocode",
                "calendars_list", "events_fetch", "events_create", "events_delete", "events_update",
                "reminders_lists", "reminders_list_icons", "reminders_fetch", "reminders_today",
                "reminders_upcoming", "reminders_overdue", "reminders_search", "reminders_get",
                "reminders_lists_get", "reminders_resolve_location", "reminders_create",
                "reminders_update", "reminders_complete", "reminders_delete", "reminders_delete_batch",
                "reminders_lists_create", "reminders_lists_rename", "reminders_lists_delete",
                "reminders_lists_update",
                "homes_list", "home_export", "rooms_list", "rooms_create", "rooms_rename",
                "rooms_remove", "zones_list", "zones_create", "zones_update", "zones_remove",
                "accessories_list", "accessories_get", "accessories_identify", "accessories_rename",
                "accessories_remove", "accessories_assign_room", "characteristics_read",
                "characteristics_write", "services_rename", "scenes_list", "scenes_create",
                "scenes_update", "scenes_execute", "scenes_remove", "automations_list",
                "automations_create", "automations_update", "automations_remove",
                "mobile_status",
            ]
        )
        XCTAssertEqual(calls.count, 71)
    }

    func testEachServiceHasItsToolsAndTheStatusTool() {
        func names(_ domain: MobileDomain) -> Set<String> {
            Set(MobileTools.tools(for: domain, backend: backend).map(\.name))
        }
        XCTAssertEqual(
            names(.health),
            ["health_fetch", "health_statistics", "workouts_fetch", "clinical_records_fetch", "mobile_status"]
        )
        XCTAssertEqual(
            names(.alarms),
            ["alarms_list", "alarms_create", "timers_create", "alarms_cancel", "mobile_status"]
        )
        XCTAssertEqual(
            names(.contacts),
            ["contacts_search", "contacts_list", "contacts_update", "contacts_create", "mobile_status"]
        )
        XCTAssertEqual(
            names(.device),
            ["device_status", "device_motion_activity", "device_location", "mobile_status"]
        )
        XCTAssertEqual(
            names(.location),
            ["location_current", "location_geocode", "location_reverse-geocode", "mobile_status"]
        )
        XCTAssertEqual(
            names(.calendar),
            ["calendars_list", "events_fetch", "events_create", "events_delete", "events_update", "mobile_status"]
        )
        XCTAssertEqual(
            names(.reminders),
            [
                "reminders_lists", "reminders_list_icons", "reminders_fetch", "reminders_today",
                "reminders_upcoming", "reminders_overdue", "reminders_search", "reminders_get",
                "reminders_lists_get", "reminders_resolve_location", "reminders_create",
                "reminders_update", "reminders_complete", "reminders_delete", "reminders_delete_batch",
                "reminders_lists_create", "reminders_lists_rename", "reminders_lists_delete",
                "reminders_lists_update", "mobile_status",
            ]
        )
        XCTAssertEqual(
            names(.home),
            [
                "homes_list", "home_export", "rooms_list", "rooms_create", "rooms_rename",
                "rooms_remove", "zones_list", "zones_create", "zones_update", "zones_remove",
                "accessories_list", "accessories_get", "accessories_identify", "accessories_rename",
                "accessories_remove", "accessories_assign_room", "characteristics_read",
                "characteristics_write", "services_rename", "scenes_list", "scenes_create",
                "scenes_update", "scenes_execute", "scenes_remove", "automations_list",
                "automations_create", "automations_update", "automations_remove", "mobile_status",
            ]
        )
        XCTAssertEqual(MobileTools.domain(of: "timers_create"), .alarms)
        XCTAssertEqual(MobileTools.domain(of: "device_status"), .device)
        XCTAssertNil(MobileTools.domain(of: "mobile_status"))
    }

    func testAnnotationsAreExplicit() {
        let reads: Set<String> = [
            "health_fetch", "health_statistics", "workouts_fetch", "clinical_records_fetch",
            "alarms_list",
            "device_status", "device_motion_activity", "device_location",
            "contacts_search", "contacts_list",
            "location_current", "location_geocode", "location_reverse-geocode",
            "calendars_list", "events_fetch",
            "reminders_lists", "reminders_list_icons", "reminders_fetch", "reminders_today",
            "reminders_upcoming", "reminders_overdue", "reminders_search", "reminders_get",
            "reminders_lists_get", "reminders_resolve_location",
            "homes_list", "home_export", "rooms_list", "zones_list", "accessories_list",
            "accessories_get", "characteristics_read", "scenes_list", "automations_list",
            "mobile_status",
        ]
        let destructive: Set<String> = [
            "alarms_cancel",
            "contacts_update",
            "events_delete", "events_update",
            "reminders_delete", "reminders_delete_batch", "reminders_lists_delete",
            "accessories_remove", "rooms_remove", "zones_remove", "scenes_remove", "automations_remove",
        ]
        for tool in MobileTools.all(backend: backend) {
            XCTAssertEqual(tool.annotations.readOnlyHint, reads.contains(tool.name), tool.name)
            XCTAssertEqual(tool.annotations.destructiveHint, destructive.contains(tool.name), tool.name)
            XCTAssertEqual(tool.annotations.openWorldHint, false, tool.name)
        }
    }

    func testRoutedToolsAreExactlyTheToolsOfTheRoutedDomains() {
        XCTAssertEqual(MobileTools.routedDomains, [.contacts, .location, .calendar, .reminders, .home])
        for tool in MobileTools.all(backend: backend) where tool.name != MobileTools.statusTool {
            let domain = MobileTools.domain(of: tool.name)
            XCTAssertNotNil(domain, tool.name)
            XCTAssertEqual(
                MobileTools.isRouted(tool.name),
                domain.map { MobileTools.routedDomains.contains($0) } ?? false,
                tool.name
            )
        }
        for domain in MobileTools.routedDomains {
            for tool in MobileTools.tools(for: domain, backend: backend)
            where tool.name != MobileTools.statusTool {
                XCTAssertTrue(MobileTools.isRouted(tool.name), tool.name)
                XCTAssertEqual(MobileTools.domain(of: tool.name), domain, tool.name)
            }
        }
        for domain in [MobileDomain.health, .alarms] {
            for tool in MobileTools.tools(for: domain, backend: backend)
            where tool.name != MobileTools.statusTool {
                XCTAssertFalse(MobileTools.isRouted(tool.name), tool.name)
            }
        }
        XCTAssertFalse(MobileTools.isRouted(MobileTools.statusTool))
        XCTAssertNil(MobileTools.domain(of: MobileTools.statusTool))
    }

    func testDescriptionsStateTheLimitsOfEachFramework() throws {
        let tools = MobileTools.all(backend: backend)
        func description(_ name: String) throws -> String {
            try XCTUnwrap(tools.first { $0.name == name }).description
        }
        XCTAssertTrue(try description("alarms_list").contains("Clock"))
        XCTAssertTrue(try description("health_fetch").contains("denied"))
        XCTAssertTrue(try description("health_fetch").contains("synced_at"))
        XCTAssertTrue(try description("device_motion_activity").contains("seven days"))
        XCTAssertTrue(try description("device_status").contains("Focus Status entitlement"))
    }

    /// MCP requires `"type": "object"`, and strict clients drop every tool if one schema lacks it.
    func testSchemasAreObjectsAtTheRoot() throws {
        for tool in MobileTools.all(backend: backend) {
            let schema = try Value(tool.inputSchema)
            XCTAssertEqual(schema.objectValue?["type"], "object", tool.name)
        }
    }

    func testRejectsUnknownArgumentsAndWrongTypes() throws {
        XCTAssertThrowsError(try validate("health_fetch", ["type": "stepCount", "surprise": true]))
        XCTAssertThrowsError(try validate("health_fetch", [:]))
        XCTAssertThrowsError(try validate("health_fetch", ["type": "stepCount", "limit": "10"]))
        XCTAssertThrowsError(try validate("health_fetch", ["type": "stepCount", "limit": 0]))
        XCTAssertThrowsError(try validate("health_fetch", ["type": "stepCount", "limit": 5000]))
        XCTAssertThrowsError(try validate("health_statistics", ["type": "stepCount", "interval": "fortnight"]))
        XCTAssertThrowsError(try validate("clinical_records_fetch", ["type": "photoRecord"]))
        XCTAssertThrowsError(try validate("alarms_cancel", [:]))
        XCTAssertThrowsError(try validate("timers_create", ["title": "Tea", "duration_seconds": 0]))
        XCTAssertThrowsError(try validate("timers_create", ["title": "Tea", "duration_seconds": 1.5]))
        XCTAssertThrowsError(try validate("mobile_status", ["verbose": true]))
        XCTAssertThrowsError(try validate("device_status", ["verbose": true]))
        XCTAssertThrowsError(try validate("device_location", ["accuracy": "best"]))
        XCTAssertThrowsError(try validate("device_motion_activity", ["limit": 0]))
        XCTAssertThrowsError(try validate("device_motion_activity", ["start": 5]))
    }

    func testAlarmSchedulesCannotBeMixed() throws {
        try validate("alarms_create", ["title": "Flight", "fire_at": "2030-01-01T06:00:00Z"])
        try validate("alarms_create", ["title": "Gym", "hour": 6, "minute": 30, "weekdays": ["monday", "friday"]])
        try validate("alarms_create", ["title": "Wake", "hour": 7, "minute": 0])
        XCTAssertThrowsError(
            try validate("alarms_create", ["title": "Both", "fire_at": "2030-01-01T06:00:00Z", "hour": 6, "minute": 0])
        )
        XCTAssertThrowsError(try validate("alarms_create", ["title": "Neither"]))
        XCTAssertThrowsError(try validate("alarms_create", ["title": "Half", "hour": 6]))
        XCTAssertThrowsError(
            try validate(
                "alarms_create",
                ["title": "Days", "fire_at": "2030-01-01T06:00:00Z", "weekdays": ["monday"]]
            )
        )
        XCTAssertThrowsError(try validate("alarms_create", ["title": "Late", "hour": 24, "minute": 0]))
        XCTAssertThrowsError(try validate("alarms_create", ["title": "Odd", "hour": 6, "minute": 0, "weekdays": []]))
        XCTAssertThrowsError(
            try validate(
                "alarms_create",
                ["title": "Twice", "hour": 6, "minute": 0, "weekdays": ["monday", "monday"]]
            )
        )
        XCTAssertThrowsError(
            try validate("alarms_create", ["title": "Day", "hour": 6, "minute": 0, "weekdays": ["mon"]])
        )
    }

    func testHealthTypeNamesAcceptFrameworkIdentifiers() {
        XCTAssertEqual(MobileTools.healthTypeName("HKQuantityTypeIdentifierStepCount"), "stepCount")
        XCTAssertEqual(MobileTools.healthTypeName("HKCategoryTypeIdentifierSleepAnalysis"), "sleepAnalysis")
        XCTAssertEqual(MobileTools.healthTypeName("HKClinicalTypeIdentifierAllergyRecord"), "allergyRecord")
        XCTAssertEqual(MobileTools.healthTypeName("heartRate"), "heartRate")
        XCTAssertEqual(MobileTools.healthTypeName("HeartRate"), "heartRate")
    }

    func testDateArgumentsAcceptTimestampsAndDays() throws {
        let arguments = MobileArguments([
            "start": "2026-01-02", "end": "2026-01-03T04:05:06.789Z", "bad": "yesterday",
        ])
        let start = try XCTUnwrap(try arguments.date("start"))
        let end = try XCTUnwrap(try arguments.date("end"))
        XCTAssertLessThan(start, end)
        XCTAssertEqual(end.timeIntervalSince1970, 1_767_413_106.789, accuracy: 0.001)
        XCTAssertThrowsError(try arguments.date("bad"))
        XCTAssertNil(try arguments.date("missing"))
    }

    private func validate(_ name: String, _ input: [String: Value]) throws {
        let tool = try XCTUnwrap(MobileTools.all(backend: backend).first { $0.name == name })
        try ToolInput.validate(input, schema: tool.inputSchema)
        if name == "alarms_create" { try MobileTools.checkAlarmSchedule(input) }
    }
}

private actor MobileToolRecorder: MobileBackend {
    var names: [String] = []
    func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        names.append(tool)
        return .object(input)
    }
}
