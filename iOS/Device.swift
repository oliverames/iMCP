import CoreLocation
import CoreMotion
import Foundation
import Intents
import OSLog
import SwiftUI
import UIKit

/// Reads the battery with UIDevice. Monitoring is turned on to read the level;
/// the level is -1, reported here as nil, while the device reports no level.
final class UIDeviceBatteryProvider: BatteryStatusProviding, @unchecked Sendable {
    func batteryReading() async -> BatteryReading {
        await MainActor.run {
            let device = UIDevice.current
            device.isBatteryMonitoringEnabled = true
            let state: BatteryReading.State
            switch device.batteryState {
            case .charging: state = .charging
            case .full: state = .full
            case .unplugged: state = .unplugged
            default: state = .unknown
            }
            return BatteryReading(
                levelPercent: device.batteryLevel >= 0 ? Int((device.batteryLevel * 100).rounded()) : nil,
                state: state,
                isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
            )
        }
    }
}

/// Reads Focus with INFocusStatusCenter.
///
/// Requires `NSFocusStatusUsageDescription` in Info.plist, the Communication
/// Notifications capability (`com.apple.developer.usernotifications.communication`),
/// and user authorization via `INFocusStatusCenter.default.requestAuthorization`.
final class FocusStatusProvider: FocusStatusProviding, @unchecked Sendable {
    func authorizationState() -> String {
        switch INFocusStatusCenter.default.authorizationStatus {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    func requestAuthorization() async {
        let center = INFocusStatusCenter.default
        guard center.authorizationStatus == .notDetermined else { return }
        await withCheckedContinuation { continuation in
            center.requestAuthorization { _ in
                continuation.resume()
            }
        }
    }

    func focusReading() async -> FocusReading {
        let center = INFocusStatusCenter.default
        switch center.authorizationStatus {
        case .authorized:
            guard let isFocused: Bool = center.focusStatus.isFocused else {
                return .unavailable("Focus status is allowed, but iOS didn't report whether Focus is on.")
            }
            return isFocused ? .focused : .notFocused
        case .denied, .restricted:
            return .unavailable(
                "Focus access is off for iMCP+. Allow it in Settings > Apps > iMCP+ > Focus."
            )
        case .notDetermined:
            return .unavailable(
                "Focus access hasn't been allowed yet. Tap Allow in Device Status, or turn Device off and back on."
            )
        @unknown default:
            return .unavailable("Focus status isn't available in this version of iOS.")
        }
    }
}

/// Reads historical activity intervals with Core Motion (the last seven days).
final class CoreMotionActivityProvider: MotionActivityProviding, @unchecked Sendable {
    private let manager = CMMotionActivityManager()

    func motionAuthorization() -> String {
        guard CMMotionActivityManager.isActivityAvailable() else { return "unavailable" }
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        default: return "notDetermined"
        }
    }

    func activityIntervals(from start: Date, to end: Date) async throws -> [MotionInterval] {
        guard CMMotionActivityManager.isActivityAvailable() else {
            throw MobileError("Motion activity isn't available on this device.")
        }
        if CMMotionActivityManager.authorizationStatus() == .denied {
            throw MobileError(
                "Motion activity is off for iMCP+. Allow it in Settings > Apps > iMCP+ > Motion & Fitness."
            )
        }
        let activities: [CMMotionActivity] = try await withCheckedThrowingContinuation { continuation in
            manager.queryActivityStarting(from: start, to: end, to: .main) { activities, error in
                if let error {
                    continuation.resume(
                        throwing: MobileError(
                            "Motion activity couldn't be read: \(error.localizedDescription)"
                        )
                    )
                } else {
                    continuation.resume(returning: activities ?? [])
                }
            }
        }
        // Core Motion reports transitions, not intervals: an activity runs
        // until the next one starts, and the last until the query's end.
        return activities.enumerated().map { index, activity in
            MotionInterval(
                start: activity.startDate,
                end: activities.indices.contains(index + 1) ? activities[index + 1].startDate : end,
                activity: Self.activityName(of: activity),
                confidence: Self.confidenceName(of: activity.confidence)
            )
        }
    }

    /// One label per interval. Core Motion can flag several at once early on;
    /// the most specific movement wins.
    private static func activityName(of activity: CMMotionActivity) -> String {
        if activity.running { return "running" }
        if activity.cycling { return "cycling" }
        if activity.automotive { return "automotive" }
        if activity.walking { return "walking" }
        if activity.stationary { return "stationary" }
        return "unknown"
    }

    private static func confidenceName(of confidence: CMMotionActivityConfidence) -> String {
        switch confidence {
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        @unknown default: return "unknown"
        }
    }
}

/// Takes one location fix with Core Location.
///
/// A fix needs the app open (When In Use authorization), so a background sync
/// refuses quickly instead of waiting out the timeout; foreground syncs queue
/// fixes the Mac can answer from. One request runs at a time.
final class CoreLocationProvider: NSObject, LocationProviding, CLLocationManagerDelegate, @unchecked Sendable {
    private var manager: CLLocationManager?
    private let lock = NSLock()
    private var fixContinuation: CheckedContinuation<LocationFixReading, Error>?
    private var fixRequestID: UUID?
    private var fixTimeoutTask: Task<Void, Never>?
    private var authorizationContinuations: [CheckedContinuation<Void, Never>] = []

    override init() {
        super.init()
    }

    @MainActor
    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let created = CLLocationManager()
        created.delegate = self
        created.desiredAccuracy = kCLLocationAccuracyHundredMeters
        self.manager = created
        let current = created.authorizationStatus
        lock.withLock {
            cachedAuthorizationStatus = current
            hasCachedAuthorizationStatus = true
        }
        return created
    }

    private var cachedAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    private var hasCachedAuthorizationStatus = false

    func authorizationState() -> String {
        let status: CLAuthorizationStatus
        if Thread.isMainThread {
            status = MainActor.assumeIsolated { ensureManager().authorizationStatus }
        } else if let cached = lock.withLock({ hasCachedAuthorizationStatus ? cachedAuthorizationStatus : nil }) {
            status = cached
        } else {
            // Read the live status without blocking on MainActor, then initialize the delegate
            // manager on MainActor so subsequent changes keep the cache fresh.
            status = CLLocationManager().authorizationStatus
            lock.withLock {
                if !hasCachedAuthorizationStatus {
                    cachedAuthorizationStatus = status
                }
            }
            Task { @MainActor [weak self] in _ = self?.ensureManager() }
        }
        switch status {
        case .authorizedWhenInUse: return "authorizedWhenInUse"
        case .authorizedAlways: return "authorizedAlways"
        case .denied: return "denied"
        case .restricted: return "restricted"
        default: return "notDetermined"
        }
    }

    func requestAuthorization() async {
        let shouldPrompt = await MainActor.run { () -> Bool in
            guard UIApplication.shared.applicationState == .active else { return false }
            let status = ensureManager().authorizationStatus
            lock.withLock { cachedAuthorizationStatus = status }
            return status == .notDetermined
        }
        guard shouldPrompt else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let first = lock.withLock { () -> Bool in
                guard cachedAuthorizationStatus == .notDetermined else {
                    continuation.resume()
                    return false
                }
                let wasEmpty = authorizationContinuations.isEmpty
                authorizationContinuations.append(continuation)
                return wasEmpty
            }
            if first {
                Task { @MainActor [weak self] in
                    self?.ensureManager().requestWhenInUseAuthorization()
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(30))
                    self?.resumeAuthorizationWaiters()
                }
            }
        }
    }

    private func resumeAuthorizationWaiters() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let current = authorizationContinuations
            authorizationContinuations.removeAll()
            return current
        }
        for continuation in continuations {
            continuation.resume()
        }
    }

    func currentFix() async throws -> LocationFixReading {
        let isActive = await MainActor.run { UIApplication.shared.applicationState == .active }
        guard isActive else {
            throw MobileError("Location needs iMCP+ to be open on the iPhone or iPad.")
        }
        let initialStatus = await MainActor.run { ensureManager().authorizationStatus }
        if initialStatus == .notDetermined {
            await requestAuthorization()
        }
        let status = await MainActor.run { ensureManager().authorizationStatus }
        switch status {
        case .denied, .restricted:
            throw MobileError("Location is off for iMCP+. Allow it in Settings > Apps > iMCP+ > Location.")
        case .notDetermined:
            throw MobileError("Location permission hasn't been decided for iMCP+ yet.")
        default:
            break
        }
        let requestID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let busy = lock.withLock { () -> Bool in
                if fixContinuation != nil { return true }
                fixContinuation = continuation
                fixRequestID = requestID
                fixTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled else { return }
                    self?.finishFix(
                        requestID: requestID,
                        with: .failure(
                            MobileError("Location timed out. Try again with iMCP+ open on the iPhone or iPad.")
                        )
                    )
                }
                return false
            }
            if busy {
                continuation.resume(throwing: MobileError("A location request is already in progress."))
                return
            }
            Task { @MainActor [weak self] in
                self?.ensureManager().requestLocation()
            }
        }
    }

    private func finishFix(requestID: UUID? = nil, with result: Result<LocationFixReading, Error>) {
        let (continuation, timeout) = lock.withLock {
            () -> (CheckedContinuation<LocationFixReading, Error>?, Task<Void, Never>?) in
            if let requestID, fixRequestID != requestID { return (nil, nil) }
            let current = fixContinuation
            let timer = fixTimeoutTask
            fixContinuation = nil
            fixRequestID = nil
            fixTimeoutTask = nil
            return (current, timer)
        }
        timeout?.cancel()
        continuation?.resume(with: result)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        lock.withLock {
            cachedAuthorizationStatus = status
            hasCachedAuthorizationStatus = true
        }
        guard status != .notDetermined else { return }
        resumeAuthorizationWaiters()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        finishFix(
            with: .success(
                LocationFixReading(
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    horizontalAccuracyMeters: location.horizontalAccuracy,
                    timestamp: location.timestamp
                )
            )
        )
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finishFix(
            with: .failure(MobileError("Location couldn't be read: \(error.localizedDescription)"))
        )
    }
}

/// Serves the Device tools on the iPhone or iPad.
///
/// The rules live in `DeviceToolLogic` (Shared) so they are unit-tested with
/// fakes; this type only wires the real providers and the outbox anchors.
/// Background delivery has no framework hook here: the app's scheduled sync
/// queues a status snapshot, new motion intervals, and any fix it can take.
struct DevicePhoneService: PhoneService {
    let domain = MobileDomain.device

    private let logic: DeviceToolLogic
    private let focusProvider: any FocusStatusProviding
    private let locationProvider: any LocationProviding

    init(
        logic: DeviceToolLogic = DeviceToolLogic(
            battery: UIDeviceBatteryProvider(),
            focus: FocusStatusProvider(),
            motion: CoreMotionActivityProvider(),
            location: CoreLocationProvider()
        )
    ) {
        self.logic = logic
        focusProvider = logic.focus
        locationProvider = logic.location
    }

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        try await logic.call(tool, args)
    }

    func status() async -> Value {
        await logic.status()
    }

    /// Asks for Location (When In Use) and Focus access. Battery needs no
    /// permission and Motion prompts on its first query, so a denial here
    /// doesn't keep the service off; the tools report the reason instead.
    func requestAuthorization() async throws {
        await locationProvider.requestAuthorization()
        await focusProvider.requestAuthorization()
    }

    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        let motionAnchor = Self.anchor(await outbox.state("device.motion.anchor"))
        let locationAnchor = Self.anchor(await outbox.state("device.location.anchor"))
        let outcome = await logic.syncOutcome(motionAnchor: motionAnchor, locationAnchor: locationAnchor)
        var state: [String: Data?] = [:]
        if let anchor = outcome.motionAnchor {
            state["device.motion.anchor"] = Data(String(anchor.timeIntervalSince1970).utf8)
        }
        if let anchor = outcome.locationAnchor {
            state["device.location.anchor"] = Data(String(anchor.timeIntervalSince1970).utf8)
        }
        try await outbox.enqueue(
            outcome.records,
            syncedAt: [.device: Date()],
            replacing: [.deviceStatus],
            state: state,
            generation: generation
        )
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}

    private static func anchor(_ data: Data?) -> Date? {
        data.flatMap { Double(String(decoding: $0, as: UTF8.self)) }.map(Date.init(timeIntervalSince1970:))
    }
}

// MARK: - View

/// The device's battery, Focus, motion, and location state, for the Device service page.
struct DeviceStatusView: View {
    @State private var details: [String: Value] = [:]

    var body: some View {
        List {
            Section {
                LabeledContent("Battery") {
                    Text(batteryText)
                }
                LabeledContent("Charging") {
                    Text(details["battery_state"]?.stringValue?.capitalizedFirst ?? "Unknown")
                }
                LabeledContent("Low Power Mode") {
                    Text(details["low_power_mode"] == .bool(true) ? "On" : "Off")
                }
                LabeledContent("Focus") {
                    Text(focusText)
                }
            } header: {
                Text("Device")
            }
            Section {
                LabeledContent("Focus") {
                    if details["focus_authorization"]?.stringValue == "notDetermined" {
                        Button("Allow") {
                            Task {
                                await FocusStatusProvider().requestAuthorization()
                                await refresh()
                            }
                        }
                    } else {
                        Text(authorizationText(details["focus_authorization"]?.stringValue, granted: "Allowed"))
                    }
                }
                LabeledContent("Motion Activity") {
                    Text(authorizationText(details["motion_authorization"]?.stringValue, granted: "Allowed"))
                }
                LabeledContent("Location") {
                    Text(authorizationText(details["location_authorization"]?.stringValue, granted: "Allowed"))
                }
            } header: {
                Text("Permissions")
            } footer: {
                if let note = details["note"]?.stringValue {
                    Text(note)
                }
            }
        }
        .navigationTitle("Device Status")
        .task { await refresh() }
        .refreshable { await refresh() }
    }

    private var batteryText: String {
        guard let level = details["battery_level_percent"]?.intValue else { return "Not reported" }
        return "\(level)%"
    }

    private var focusText: String {
        switch details["focus_is_focused"] {
        case .bool(true): return "On"
        case .bool(false): return "Off"
        default: return "Not available"
        }
    }

    private func authorizationText(_ state: String?, granted: String) -> String {
        switch state {
        case "authorized", "authorizedWhenInUse", "authorizedAlways": return granted
        case "denied", "restricted": return "Off"
        case "notDetermined": return "Not Asked"
        default: return state?.capitalizedFirst ?? "Unavailable"
        }
    }

    private func refresh() async {
        if case .object(let object) = await DevicePhoneService().status() {
            details = object
        }
    }
}
