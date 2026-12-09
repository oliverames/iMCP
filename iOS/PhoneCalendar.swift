import EventKit
import Foundation

/// Serves this device's calendars and events for the Calendar tools.
///
/// Calls go straight to the shared Calendar service, so the phone returns
/// exactly what iMCP+ on the Mac returns for the same tool. There is no sync
/// cache in this version: calls are live only, and sync only records when it last ran.
struct CalendarPhoneService: PhoneService {
    let domain = MobileDomain.calendar

    // MARK: - Tools

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        guard let match = CalendarService.shared.tools.first(where: { $0.name == tool }) else {
            throw MobileError("Unknown Calendar tool: \(tool)")
        }
        return try await match.callAsFunction(args.values)
    }

    // MARK: - PhoneService

    func status() async -> Value {
        let authorization = EKEventStore.authorizationStatus(for: .event)
        let state: String
        switch authorization {
        case .notDetermined: state = "notDetermined"
        case .restricted: state = "restricted"
        case .denied: state = "denied"
        case .fullAccess: state = "fullAccess"
        case .writeOnly: state = "writeOnly"
        @unknown default: state = "unknown"
        }
        var object: [String: Value] = ["authorization": .string(state)]
        if authorization != .fullAccess {
            object["note"] =
                "Calendar isn't fully allowed for iMCP+ on this device. Turn on Calendar in iMCP+ here, and allow full access when iOS asks."
        }
        return .object(object)
    }

    func requestAuthorization() async throws {
        try await CalendarService.shared.activate()
    }

    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        try await outbox.enqueue([], syncedAt: [.calendar: Date()], generation: generation)
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}
}
