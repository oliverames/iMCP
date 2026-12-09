import EventKit
import Foundation

/// Serves this device's reminders for the public EventKit Reminders tools.
///
/// Calls go straight to the shared Reminders service, so the phone returns
/// exactly what iMCP+ on the Mac returns for the same tool. There is no sync
/// cache in this version: calls are live only, and sync only records when it last ran.
/// The private ReminderKit tools, `reminders_show`, and `reminders_status` stay on the Mac.
struct RemindersPhoneService: PhoneService {
    let domain = MobileDomain.reminders

    /// Tools that only exist on the Mac, refused here rather than answered by the Mac service.
    private static let macOnlyTools: Set<String> = RemindersPrivate.toolNames.union([
        "reminders_show", "reminders_status",
    ])

    // MARK: - Tools

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        if Self.macOnlyTools.contains(tool) {
            throw MobileError("\(tool) is only available in iMCP+ on the Mac.")
        }
        guard let match = RemindersService.shared.tools.first(where: { $0.name == tool }) else {
            throw MobileError("Unknown Reminders tool: \(tool)")
        }
        return try await match.callAsFunction(args.values)
    }

    // MARK: - PhoneService

    func status() async -> Value {
        let authorization = EKEventStore.authorizationStatus(for: .reminder)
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
                "Reminders isn't fully allowed for iMCP+ on this device. Turn on Reminders in iMCP+ here, and allow full access when iOS asks."
        }
        return .object(object)
    }

    func requestAuthorization() async throws {
        try await RemindersService.shared.activate()
    }

    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        try await outbox.enqueue([], syncedAt: [.reminders: Date()], generation: generation)
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}
}
