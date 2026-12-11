import CryptoKit
import XCTest

/// The Device tools' shaping and refusals, driven by fake providers.
/// The iOS adapters (UIDevice, INFocusStatusCenter, CoreMotion, CoreLocation)
/// are thin; everything they feed into is decided in `DeviceToolLogic`.
final class DeviceToolsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func logic(
        battery: BatteryReading = BatteryReading(levelPercent: 82, state: .charging, isLowPowerMode: false),
        focus: FocusReading = .unavailable("Focus needs the entitlement."),
        motion: FakeMotion = FakeMotion(intervals: []),
        location: FakeLocation = FakeLocation(fix: nil)
    ) -> DeviceToolLogic {
        DeviceToolLogic(
            battery: FakeBattery(battery),
            focus: FakeFocus(focus),
            motion: motion,
            location: location,
            now: { [now] in now }
        )
    }

    func testDeviceKindsBelongToTheDeviceDomain() {
        XCTAssertEqual(MobileKind.deviceStatus.domain, .device)
        XCTAssertEqual(MobileKind.motionActivity.domain, .device)
        XCTAssertEqual(MobileKind.deviceLocationFix.domain, .device)
    }

    func testStatusPayloadShapesBatteryAndFocus() async throws {
        let value = try await logic().call("device_status", MobileArguments([:]))
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["source"], "live")
        let result = try XCTUnwrap(object["results"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(result["battery_level_percent"], .int(82))
        XCTAssertEqual(result["battery_state"], "charging")
        XCTAssertEqual(result["low_power_mode"], .bool(false))
        XCTAssertEqual(result["focus"], .null)
        XCTAssertEqual(result["focus_note"]?.stringValue, "Focus needs the entitlement.")
        XCTAssertEqual(object["note"]?.stringValue, "Focus needs the entitlement.")
    }

    func testStatusReportsUnknownBatteryLevelAsNull() async throws {
        let logic = logic(
            battery: BatteryReading(levelPercent: nil, state: .unknown, isLowPowerMode: true),
            focus: .focused
        )
        let value = try await logic.call("device_status", MobileArguments([:]))
        let result = try XCTUnwrap(value.objectValue?["results"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(result["battery_level_percent"], .null)
        XCTAssertEqual(result["battery_state"], "unknown")
        XCTAssertEqual(result["low_power_mode"], .bool(true))
        XCTAssertEqual(result["focus"]?.objectValue?["is_focused"], .bool(true))
        XCTAssertNil(value.objectValue?["note"])
    }

    func testStatusReportsNotFocused() async throws {
        let value = try await logic(focus: .notFocused).call("device_status", MobileArguments([:]))
        let result = try XCTUnwrap(value.objectValue?["results"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(result["focus"]?.objectValue?["is_focused"], .bool(false))
    }

    func testMotionReturnsNewestFirstWithinTheRange() async throws {
        let intervals = [
            interval(-60, activity: "stationary"),
            interval(-3_600, activity: "walking"),
            interval(-86_400, activity: "running"),
            interval(-200_000, activity: "cycling"),
        ]
        let value = try await logic(motion: FakeMotion(intervals: intervals))
            .call("device_motion_activity", MobileArguments(["limit": .int(2)]))
        let results = try XCTUnwrap(value.objectValue?["results"]?.arrayValue)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].objectValue?["activity"], "stationary")
        XCTAssertEqual(results[1].objectValue?["activity"], "walking")
        XCTAssertEqual(results[1].objectValue?["confidence"], "high")
        XCTAssertEqual(results[1].objectValue?["duration_seconds"], .double(1_800))
    }

    func testMotionRangeValidation() async throws {
        let logic = logic(motion: FakeMotion(intervals: []))
        // start at or after end refuses before any provider is asked.
        do {
            _ = try await logic.call(
                "device_motion_activity",
                MobileArguments(["start": .string("2033-01-02"), "end": .string("2033-01-01")])
            )
            XCTFail("A reversed range must refuse.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("start must be before end"))
        }
        // A range entirely in the future refuses too (end clamps to now).
        do {
            _ = try await logic.call(
                "device_motion_activity",
                MobileArguments(["start": .string("2034-01-01"), "end": .string("2034-01-02")])
            )
            XCTFail("A future range must refuse.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("start must be before end"))
        }
    }

    func testMotionNotesTheSevenDayRetention() async throws {
        let start = MobileArguments.format(now.addingTimeInterval(-30 * 86_400))
        let value = try await logic(motion: FakeMotion(intervals: []))
            .call("device_motion_activity", MobileArguments(["start": .string(start)]))
        XCTAssertTrue(value.objectValue?["note"]?.stringValue?.contains("seven days") == true)
    }

    func testMotionProviderRefusalPropagates() async throws {
        let motion = FakeMotion(intervals: [], error: MobileError("Motion activity is off for iMCP+."))
        do {
            _ = try await logic(motion: motion).call("device_motion_activity", MobileArguments([:]))
            XCTFail("A refused motion query must refuse.")
        } catch {
            XCTAssertEqual(String(describing: error), "Motion activity is off for iMCP+.")
        }
    }

    func testLocationPayload() async throws {
        let fix = LocationFixReading(
            latitude: 44.4759,
            longitude: -73.2121,
            horizontalAccuracyMeters: 65,
            timestamp: now
        )
        let value = try await logic(location: FakeLocation(fix: fix))
            .call("device_location", MobileArguments([:]))
        let result = try XCTUnwrap(value.objectValue?["results"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(result["latitude"], .double(44.4759))
        XCTAssertEqual(result["longitude"], .double(-73.2121))
        XCTAssertEqual(result["horizontal_accuracy_m"], .double(65))
        XCTAssertEqual(result["captured_at"]?.stringValue, MobileArguments.format(now))
    }

    func testLocationRefusalPropagates() async throws {
        let location = FakeLocation(fix: nil, error: MobileError("Location is off for iMCP+."))
        do {
            _ = try await logic(location: location).call("device_location", MobileArguments([:]))
            XCTFail("A refused location fix must refuse.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Location is off"))
        }
    }

    func testSyncQueuesSnapshotMotionAndFixAndAdvancesAnchors() async throws {
        let motionAnchor = now.addingTimeInterval(-3_600)
        let intervals = [
            interval(-4_000, activity: "walking"),
            interval(-1_800, activity: "stationary"),
            interval(-7_200, activity: "running"),
        ]
        let fix = LocationFixReading(
            latitude: 1,
            longitude: 2,
            horizontalAccuracyMeters: 10,
            timestamp: now.addingTimeInterval(-60)
        )
        let outcome = await logic(
            motion: FakeMotion(intervals: intervals),
            location: FakeLocation(fix: fix)
        )
        .syncOutcome(motionAnchor: motionAnchor, locationAnchor: nil)
        let kinds = outcome.records.map(\.kind)
        XCTAssertEqual(kinds.filter { $0 == .deviceStatus }.count, 1)
        XCTAssertEqual(
            kinds.filter { $0 == .motionActivity }.count,
            2,
            "The interval ending before the anchor is left to the last sync."
        )
        XCTAssertEqual(kinds.filter { $0 == .deviceLocationFix }.count, 1)
        XCTAssertEqual(outcome.motionAnchor, now)
        XCTAssertEqual(outcome.locationAnchor, fix.timestamp)
        let status = try XCTUnwrap(outcome.records.first { $0.kind == .deviceStatus })
        XCTAssertEqual(status.id, "current")
        let payload = try XCTUnwrap(try JSONDecoder().decode(Value.self, from: XCTUnwrap(status.payload)))
        XCTAssertEqual(payload.objectValue?["battery_level_percent"], .int(82))
    }

    func testSyncWithoutFixOrMotionStillQueuesTheSnapshot() async throws {
        let motion = FakeMotion(intervals: [], error: MobileError("Motion activity is off."))
        let location = FakeLocation(fix: nil, error: MobileError("Location needs iMCP+ open."))
        let anchor = now.addingTimeInterval(-3_600)
        let outcome = await logic(motion: motion, location: location)
            .syncOutcome(motionAnchor: anchor, locationAnchor: anchor)
        XCTAssertEqual(outcome.records.map(\.kind), [.deviceStatus])
        XCTAssertEqual(outcome.motionAnchor, anchor, "A refused motion query keeps its anchor for the next sync.")
        XCTAssertEqual(outcome.locationAnchor, anchor)
    }

    func testSyncSkipsAFixItAlreadyQueued() async throws {
        let fix = LocationFixReading(
            latitude: 1,
            longitude: 2,
            horizontalAccuracyMeters: 10,
            timestamp: now.addingTimeInterval(-3_600)
        )
        let outcome = await logic(
            motion: FakeMotion(intervals: []),
            location: FakeLocation(fix: fix)
        )
        .syncOutcome(motionAnchor: nil, locationAnchor: now.addingTimeInterval(-1_800))
        XCTAssertEqual(outcome.records.map(\.kind), [.deviceStatus])
        XCTAssertEqual(outcome.locationAnchor, now.addingTimeInterval(-1_800))
    }

    /// The interval that starts `offset` seconds before `now` and runs 1,800 s.
    private func interval(_ offset: TimeInterval, activity: String) -> MotionInterval {
        MotionInterval(
            start: now.addingTimeInterval(offset),
            end: now.addingTimeInterval(offset + 1_800),
            activity: activity,
            confidence: "high"
        )
    }
}

/// The Mac answers Device reads from its cache while the phone is away.
final class DeviceCacheTests: XCTestCase {
    private func makeService() throws -> (MobileService, MobileCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        return (MobileService(cache: cache, reconnectGrace: .milliseconds(50)), cache, directory)
    }

    func testOfflineDeviceReadsAnswerFromTheCache() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let syncedAt = Date().addingTimeInterval(-60)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["device": syncedAt],
                records: [
                    MobileRecord(
                        kind: .deviceStatus,
                        id: "current",
                        key: nil,
                        start: syncedAt,
                        end: nil,
                        payload: Data(#"{"battery_level_percent":55,"battery_state":"full"}"#.utf8)
                    ),
                    MobileRecord(
                        kind: .motionActivity,
                        id: "1",
                        key: "walking",
                        start: syncedAt.addingTimeInterval(-3_600),
                        end: syncedAt.addingTimeInterval(-1_800),
                        payload: Data(#"{"activity":"walking"}"#.utf8)
                    ),
                    MobileRecord(
                        kind: .deviceLocationFix,
                        id: "2",
                        key: nil,
                        start: syncedAt.addingTimeInterval(-120),
                        end: syncedAt.addingTimeInterval(-120),
                        payload: Data(#"{"latitude":44.4}"#.utf8)
                    ),
                ]
            )
        )
        let status = try await service.call("device_status", [:])
        XCTAssertEqual(status.objectValue?["source"], "cache")
        XCTAssertEqual(
            status.objectValue?["results"]?.arrayValue?.first?.objectValue?["battery_level_percent"],
            .int(55)
        )

        let motion = try await service.call("device_motion_activity", [:])
        XCTAssertEqual(motion.objectValue?["results"]?.arrayValue?.count, 1)

        let location = try await service.call("device_location", [:])
        XCTAssertEqual(location.objectValue?["results"]?.arrayValue?.first?.objectValue?["latitude"], .double(44.4))
    }
}

// MARK: - Fakes

private struct FakeBattery: BatteryStatusProviding {
    let reading: BatteryReading
    init(_ reading: BatteryReading) { self.reading = reading }
    func batteryReading() async -> BatteryReading { reading }
}

private struct FakeFocus: FocusStatusProviding {
    let reading: FocusReading
    var authorization: String
    init(_ reading: FocusReading, authorization: String? = nil) {
        self.reading = reading
        if let authorization {
            self.authorization = authorization
        } else {
            switch reading {
            case .focused, .notFocused: self.authorization = "authorized"
            case .unavailable: self.authorization = "notDetermined"
            }
        }
    }
    func authorizationState() -> String { authorization }
    func focusReading() async -> FocusReading { reading }
}

private struct FakeMotion: MotionActivityProviding {
    var intervals: [MotionInterval]
    var error: Error?
    var authorization = "authorized"

    func motionAuthorization() -> String { authorization }

    func activityIntervals(from: Date, to: Date) async throws -> [MotionInterval] {
        if let error { throw error }
        return intervals
    }
}

private struct FakeLocation: LocationProviding {
    var fix: LocationFixReading?
    var error: Error?
    var authorization = "authorizedWhenInUse"

    func authorizationState() -> String { authorization }

    func requestAuthorization() async {}

    func currentFix() async throws -> LocationFixReading {
        if let error { throw error }
        return try XCTUnwrap(fix)
    }
}
