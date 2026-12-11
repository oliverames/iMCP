import Foundation
import UIKit

/// Answers the Location tools from this device's location manager.
///
/// The shared Location service returns the same shapes on iOS as on the Mac,
/// so calls go straight to its tools and their results come back unchanged.
/// A sync queues the current fix, so the Mac can answer while this device is away.
struct LocationPhoneService: PhoneService {
    let domain = MobileDomain.location

    // MARK: - Tools

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        switch tool {
        case "location_current", "location_geocode", "location_reverse-geocode":
            guard let delegate = await sharedTools().first(where: { $0.name == tool }) else {
                throw MobileError("Unknown Location tool: \(tool)")
            }
            return try await delegate.callAsFunction(args.values)
        default:
            throw MobileError("Unknown Location tool: \(tool)")
        }
    }

    // MARK: - PhoneService

    func status() async -> Value {
        let authorized = await isActivated()
        var object: [String: Value] = ["authorized": .bool(authorized)]
        if !authorized {
            object["note"] = "Location is off for iMCP+. Allow it in Settings > Apps > iMCP+."
        }
        return .object(object)
    }

    func requestAuthorization() async throws {
        try await activate()
    }

    /// Queues the current fix if one can be had; a failure queues nothing.
    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        // CoreLocation with When-In-Use permission cannot obtain a fix in the background;
        // avoid burning background refresh budget waiting for it to fail.
        let isActive = await MainActor.run { UIApplication.shared.applicationState == .active }
        guard isActive else { return }
        var records: [MobileRecord] = []
        if let current = await sharedTools().first(where: { $0.name == "location_current" }),
            let value = try? await current.callAsFunction([:]),
            let payload = try? JSONEncoder().encode(value)
        {
            records = [
                MobileRecord(
                    kind: .locationFix,
                    id: "current",
                    key: nil,
                    start: Date(),
                    end: nil,
                    payload: payload
                )
            ]
        }
        if !records.isEmpty {
            try await outbox.enqueue(records, syncedAt: [.location: Date()], generation: generation)
        }
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}

    // MARK: - Shared service

    // LocationService creates its location manager on first use,
    // so every touch of the shared service stays on the main actor.

    @MainActor
    private func sharedTools() -> [Tool] {
        LocationService.shared.tools
    }

    @MainActor
    private func isActivated() async -> Bool {
        await LocationService.shared.isActivated
    }

    @MainActor
    private func activate() async throws {
        try await LocationService.shared.activate()
    }
}
