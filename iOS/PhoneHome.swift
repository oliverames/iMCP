import Foundation

/// Serves the Home tools from HomeKit on this device.
///
/// HomeKit work happens through the one shared `HomeKitBackend`, whose store
/// owns the `HMHomeManager` and its delegate callbacks for the app's lifetime.
/// Changes are confirmed on the Mac first, so this service just performs them.
struct HomePhoneService: PhoneService {
    let domain = MobileDomain.home

    func call(_ tool: String, _ args: MobileArguments) async throws -> Value {
        do {
            return try await HomeBackendHolder.call(tool, args.values)
        } catch {
            throw MobileError(homeErrorMessage(error))
        }
    }

    /// Reports HomeKit access without prompting: reading the store never
    /// creates its manager, so an untouched store reports "notLoaded".
    func status() async -> Value {
        let info = await HomeBackendHolder.status
        var object: [String: Value] = [
            "available": .bool(info.available),
            "authorization": .string(info.authorization),
        ]
        if !PhoneSettings.isEnabled(.home) {
            object["note"] = "Turn Home on to check access"
        } else if info.authorization == "denied" {
            object["note"] = "Allow Home access for iMCP+ in Settings, then try again."
        }
        return .object(object)
    }

    /// Loading the store creates its manager, which presents the Home prompt.
    func requestAuthorization() async throws {
        do {
            try await HomeBackendHolder.ensureLoaded()
        } catch {
            throw MobileError(homeErrorMessage(error))
        }
    }

    /// Home tools answer live, so there is nothing to queue for the Mac.
    func sync(into outbox: MobileOutbox, generation: Int) async throws {
        try await outbox.enqueue([], syncedAt: [.home: Date()], generation: generation)
    }

    func startBackgroundDelivery() async {}

    func stopBackgroundDelivery() async {}
}

/// The app's one HomeKit backend, kept on the main actor with its store.
@MainActor
private enum HomeBackendHolder {
    static let backend = HomeKitBackend()

    static func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        try await backend.call(tool, input)
    }

    static func ensureLoaded() async throws {
        try await backend.store.ensureLoaded()
    }

    /// Whether HomeKit is compiled in, and what a manager created so far says.
    /// Never creates the manager: asking would prompt before the user turns Home on.
    static var status: (available: Bool, authorization: String) {
        let store = backend.store
        guard store.manager != nil else { return (HomeKitStore.hasHomeKit, "notLoaded") }
        let authorization: String
        switch store.access {
        case .allowed: authorization = "authorized"
        case .denied: authorization = "denied"
        case .checking: authorization = "checking"
        case .notRequested: authorization = "notRequested"
        }
        return (HomeKitStore.hasHomeKit, authorization)
    }
}
