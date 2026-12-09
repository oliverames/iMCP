import Contacts
import Foundation

/// Answers the Contacts tools from this device's Contacts store.
///
/// The shared Contacts service returns the same shapes on iOS as on the Mac,
/// so calls go straight to its tools and their results come back unchanged.
/// Nothing is queued for sync: the tools need this device reachable.
struct ContactsPhoneService: PhoneService {
    let domain = MobileDomain.contacts

    // MARK: - Tools

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        switch tool {
        case "contacts_me":
            throw MobileError(
                "contacts_me isn't available on iOS because iOS has no My Card lookup. iMCP+ on your Mac answers it."
            )
        case "contacts_search", "contacts_list", "contacts_update", "contacts_create":
            guard let delegate = ContactsService.shared.tools.first(where: { $0.name == tool }) else {
                throw MobileError("Unknown Contacts tool: \(tool)")
            }
            return try await delegate.callAsFunction(args.values)
        default:
            throw MobileError("Unknown Contacts tool: \(tool)")
        }
    }

    // MARK: - PhoneService

    func status() async -> Value {
        let state: String
        let note: String?
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
            state = "authorized"
            note = nil
        case .limited:
            state = "limited"
            note = nil
        case .denied:
            state = "denied"
            note = "Contacts are off for iMCP+. Allow them in Settings > Apps > iMCP+."
        case .restricted:
            state = "restricted"
            note = "Contacts are restricted on this device, so iMCP+ can't use them."
        case .notDetermined:
            state = "notDetermined"
            note = "iMCP+ hasn't asked for Contacts yet. Turn Contacts on in iMCP+ to allow it."
        @unknown default:
            state = "unknown"
            note = nil
        }
        var object: [String: Value] = ["authorization": .string(state)]
        if let note { object["note"] = .string(note) }
        return .object(object)
    }

    func requestAuthorization() async throws {
        try await ContactsService.shared.activate()
    }

    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        try await outbox.enqueue([], syncedAt: [.contacts: Date()], generation: generation)
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}
}
