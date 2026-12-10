import Foundation
import MCP

// Device tools for the paired iPhone or iPad: battery and Focus status,
// motion activity, and the current location fix (imcp_plus#8, slice 1).
//
// The iOS app supplies the providers below (UIDevice, INFocusStatusCenter,
// CoreMotion, CoreLocation); everything that decides what a tool returns,
// or refuses, lives here so unit tests can drive it with fakes and no device.
//
// Deferred from this slice, with the evidence in the repo today:
// - Phone HomeKit: iOS/iOS.entitlements has no com.apple.HomeKit and the iOS
//   target has no NSHomeKitUsageDescription (only the Mac and Helper targets
//   do). Adding the entitlement without a provisioning profile that carries
//   the HomeKit capability breaks device signing, and the Mac already serves
//   Home through its helper.
// - Phone camera: NSCameraUsageDescription exists for the pairing scan, but a
//   capture tool needs foreground session/permission handling and an image
//   payload path that haven't been designed or verified on a device.
// - NFC: no com.apple.developer.nfc.readersession entitlement and no
//   NFCReaderUsageDescription anywhere in the iOS target.
// - Focus values: INFocusStatusCenter needs the Focus Status entitlement
//   (com.apple.developer.focus-status), which iOS.entitlements doesn't carry,
//   so device_status reports focus as unavailable until it is added.
// - Continuous location: significant-change monitoring needs Always location
//   authorization and the location background mode; neither is requested yet.
//   Each sync still queues the newest fix it can take while the app is open.

struct BatteryReading: Equatable, Sendable {
    enum State: String, Sendable {
        case unknown, unplugged, charging, full
    }

    /// Whole percent, or nil while the device reports no level.
    var levelPercent: Int?
    var state: State
    var isLowPowerMode: Bool
}

enum FocusReading: Equatable, Sendable {
    case focused
    case notFocused
    /// Why Focus can't be read, in words for the tool result.
    case unavailable(String)
}

struct MotionInterval: Equatable, Sendable {
    var start: Date
    var end: Date
    /// stationary, walking, running, cycling, automotive, or unknown.
    var activity: String
    /// low, medium, high, or unknown.
    var confidence: String
}

struct LocationFixReading: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var horizontalAccuracyMeters: Double
    var timestamp: Date
}

/// What the phone reads for `device_status`. The iOS app uses UIDevice.
protocol BatteryStatusProviding: Sendable {
    func batteryReading() async -> BatteryReading
}

/// What the phone reads for the Focus half of `device_status`.
protocol FocusStatusProviding: Sendable {
    func focusReading() async -> FocusReading
}

/// Historical motion activity, as Core Motion reports it. iOS only.
protocol MotionActivityProviding: Sendable {
    /// authorized, denied, restricted, notDetermined, or unavailable.
    func motionAuthorization() -> String
    func activityIntervals(from: Date, to: Date) async throws -> [MotionInterval]
}

/// The phone's current location fix. iOS only.
protocol LocationProviding: Sendable {
    /// notDetermined, denied, restricted, authorizedWhenInUse, or authorizedAlways.
    func authorizationState() -> String
    /// Asks for When In Use authorization; returns at once once decided.
    func requestAuthorization() async
    /// Throws `MobileError` with the reason when no fix can be taken.
    func currentFix() async throws -> LocationFixReading
}

/// Answers the Device tools and builds the records a sync queues.
///
/// The iOS `DevicePhoneService` is a thin wrapper around this type,
/// so the refusal and shaping rules are tested on the Mac with fakes.
struct DeviceToolLogic: Sendable {
    let battery: any BatteryStatusProviding
    let focus: any FocusStatusProviding
    let motion: any MotionActivityProviding
    let location: any LocationProviding
    var now: @Sendable () -> Date = { Date() }

    /// How far back Core Motion keeps activity.
    static let motionRetention: TimeInterval = 7 * 86_400
    /// How far back `device_motion_activity` looks when given no start.
    static let defaultMotionWindow: TimeInterval = 86_400

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        switch tool {
        case "device_status":
            return await statusResult()
        case "device_motion_activity":
            return try await motionResult(args)
        case "device_location":
            let fix = try await location.currentFix()
            return MobileEnvelope.make(
                domain: .device,
                source: .live,
                syncedAt: now(),
                results: [Self.locationPayload(fix)]
            )
        default:
            throw MobileError("Unknown Device tool: \(tool)")
        }
    }

    private func statusResult() async -> Value {
        let reading = await battery.batteryReading()
        let focus = await focus.focusReading()
        var note: String?
        if case .unavailable(let reason) = focus { note = reason }
        return MobileEnvelope.make(
            domain: .device,
            source: .live,
            syncedAt: now(),
            results: [Self.statusPayload(battery: reading, focus: focus, at: now())],
            note: note
        )
    }

    private func motionResult(_ args: MobileArguments) async throws -> Value {
        let (start, end) = try Self.motionRange(args, now: now())
        let intervals = try await motion.activityIntervals(from: start, to: end)
        let overlapping =
            intervals
            .filter { $0.end > start && $0.start < end }
            .sorted { $0.start > $1.start }
        var note: String?
        if end.timeIntervalSince(start) > Self.motionRetention {
            note = "Motion activity is kept for the last seven days only, so older activity isn't included."
        }
        return MobileEnvelope.make(
            domain: .device,
            source: .live,
            syncedAt: now(),
            results: overlapping.prefix(args.limit()).map(Self.motionPayload),
            note: note
        )
    }

    /// The range a motion query covers: `end` defaults to now, `start` to a day before it.
    /// An end in the future clamps to now, because Core Motion only answers for the past.
    static func motionRange(_ args: MobileArguments, now: Date) throws -> (start: Date, end: Date) {
        let requestedEnd = try args.date("end") ?? now
        let end = min(requestedEnd, now)
        let start = try args.date("start") ?? end.addingTimeInterval(-defaultMotionWindow)
        guard start < end else {
            throw MobileError("start must be before end, and motion activity is only available for past times.")
        }
        return (start, end)
    }

    /// Permissions and availability, for `mobile_status` and the iOS app's screen.
    func status() async -> Value {
        let reading = await battery.batteryReading()
        let focus = await focus.focusReading()
        var object: [String: Value] = [
            "available": .bool(true),
            "battery_level_percent": reading.levelPercent.map { .int($0) } ?? .null,
            "battery_state": .string(reading.state.rawValue),
            "low_power_mode": .bool(reading.isLowPowerMode),
            "motion_authorization": .string(motion.motionAuthorization()),
            "location_authorization": .string(location.authorizationState()),
        ]
        var notes: [String] = []
        switch focus {
        case .focused:
            object["focus_is_focused"] = .bool(true)
        case .notFocused:
            object["focus_is_focused"] = .bool(false)
        case .unavailable(let reason):
            object["focus_is_focused"] = .null
            notes.append(reason)
        }
        let authorization = location.authorizationState()
        if authorization == "denied" || authorization == "restricted" {
            notes.append(
                "Location is off for iMCP+. Allow it in Settings > Apps > iMCP+ > Location to use device_location."
            )
        }
        if motion.motionAuthorization() == "denied" || motion.motionAuthorization() == "restricted" {
            notes.append(
                "Motion activity is off for iMCP+. Allow it in Settings > Apps > iMCP+ > Motion & Fitness to use device_motion_activity."
            )
        }
        if !notes.isEmpty { object["note"] = .string(notes.joined(separator: " ")) }
        return .object(object)
    }

    /// What one sync queues: the latest status snapshot, the motion intervals
    /// since `motionAnchor`, and the newest location fix taken after
    /// `locationAnchor`. A provider that refuses leaves its part out and its
    /// anchor where it was, so the next sync tries again; the status snapshot
    /// is always queued. The caller replaces `deviceStatus` records with it.
    func syncOutcome(motionAnchor: Date?, locationAnchor: Date?) async -> (
        records: [MobileRecord], motionAnchor: Date?, locationAnchor: Date?
    ) {
        let at = now()
        var records: [MobileRecord] = []
        let reading = await battery.batteryReading()
        let focus = await focus.focusReading()
        records.append(
            MobileRecord(
                kind: .deviceStatus,
                id: "current",
                key: nil,
                start: at,
                end: nil,
                payload: try? Self.data(Self.statusPayload(battery: reading, focus: focus, at: at))
            )
        )

        var newMotionAnchor = motionAnchor
        let motionStart = motionAnchor ?? at.addingTimeInterval(-Self.motionRetention)
        if let intervals = try? await motion.activityIntervals(from: motionStart, to: at) {
            for interval in intervals where interval.end > motionStart {
                records.append(
                    MobileRecord(
                        kind: .motionActivity,
                        id: String(interval.start.timeIntervalSince1970),
                        key: interval.activity,
                        start: interval.start,
                        end: interval.end,
                        payload: try? Self.data(Self.motionPayload(interval))
                    )
                )
            }
            newMotionAnchor = at
        }

        var newLocationAnchor = locationAnchor
        if let fix = try? await location.currentFix(),
            fix.timestamp > (locationAnchor ?? .distantPast)
        {
            records.append(
                MobileRecord(
                    kind: .deviceLocationFix,
                    id: String(fix.timestamp.timeIntervalSince1970),
                    key: nil,
                    start: fix.timestamp,
                    end: fix.timestamp,
                    payload: try? Self.data(Self.locationPayload(fix))
                )
            )
            newLocationAnchor = fix.timestamp
        }
        return (records, newMotionAnchor, newLocationAnchor)
    }

    // MARK: - Payloads

    static func statusPayload(battery: BatteryReading, focus: FocusReading, at date: Date) -> Value {
        var object: [String: Value] = [
            "captured_at": .string(MobileArguments.format(date)),
            "battery_level_percent": battery.levelPercent.map { .int($0) } ?? .null,
            "battery_state": .string(battery.state.rawValue),
            "low_power_mode": .bool(battery.isLowPowerMode),
        ]
        switch focus {
        case .focused:
            object["focus"] = .object(["is_focused": .bool(true)])
        case .notFocused:
            object["focus"] = .object(["is_focused": .bool(false)])
        case .unavailable(let reason):
            object["focus"] = .null
            object["focus_note"] = .string(reason)
        }
        return .object(object)
    }

    static func motionPayload(_ interval: MotionInterval) -> Value {
        .object([
            "start": .string(MobileArguments.format(interval.start)),
            "end": .string(MobileArguments.format(interval.end)),
            "duration_seconds": .double(interval.end.timeIntervalSince(interval.start)),
            "activity": .string(interval.activity),
            "confidence": .string(interval.confidence),
        ])
    }

    static func locationPayload(_ fix: LocationFixReading) -> Value {
        .object([
            "latitude": .double(fix.latitude),
            "longitude": .double(fix.longitude),
            "horizontal_accuracy_m": .double(fix.horizontalAccuracyMeters),
            "captured_at": .string(MobileArguments.format(fix.timestamp)),
        ])
    }

    private static func data(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
