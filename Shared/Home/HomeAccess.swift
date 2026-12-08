import Foundation

/// Where iMCP Helper stands with Home access.
enum HomeAccess: String, Codable, Sendable {
    /// Nobody pressed Allow yet, so macOS hasn't been asked.
    case notRequested
    /// Asked for, and macOS or HomeKit hasn't answered yet.
    case checking
    case allowed
    case denied
}

/// Loads HomeKit in iMCP Helper, only once the person has pressed Allow in iMCP.
///
/// Creating an `HMHomeManager` is what makes macOS ask for Home access,
/// so nothing may create one before then, such as a start of the helper for the Notes tools.
/// The request is remembered, so later starts load HomeKit as usual.
@MainActor
final class HomeAccessGate {
    nonisolated static let requestedKey = "homeAccessRequested"
    nonisolated static let notRequestedMessage = "Press Allow in iMCP+'s Home settings to give it Home access."

    /// What the gate asks of HomeKit, which tests replace.
    struct HomeKit {
        /// Loads HomeKit, creating its manager the first time.
        var load: @MainActor () async throws -> Void
        /// What macOS says about access, as far as HomeKit knows.
        var access: @MainActor () -> HomeAccess
        /// An error in words for iMCP's Settings.
        var message: @MainActor (any Error) -> String
        /// Waits before HomeKit is tried again.
        var pause: @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    }

    /// Whether the person asked for Home access, now or before an earlier restart.
    nonisolated static func isRequested(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: requestedKey)
    }

    /// The attempt to load HomeKit, which goes on until it works.
    private(set) var loading: Task<Void, Never>?
    private var isLoaded = false
    /// Why the last attempt failed.
    private var problem: String?

    private let defaults: UserDefaults
    private let homeKit: HomeKit
    private let publish: @MainActor (HomeAccess, _ ready: Bool, _ detail: String?) -> Void

    init(
        defaults: UserDefaults,
        homeKit: HomeKit,
        publish: @escaping @MainActor (HomeAccess, _ ready: Bool, _ detail: String?) -> Void
    ) {
        self.defaults = defaults
        self.homeKit = homeKit
        self.publish = publish
    }

    /// At the helper's start. It loads HomeKit only if the person asked before.
    func start() {
        if Self.isRequested(in: defaults) {
            load()
        } else {
            publish(.notRequested, false, nil)
        }
    }

    /// The person pressed Allow.
    func request() {
        defaults.set(true, forKey: Self.requestedKey)
        load()
    }

    /// HomeKit reported that access changed, such as when the person answered the prompt.
    func accessChanged() {
        guard loading != nil else { return }
        let access = homeKit.access()
        let ready = isLoaded && access == .allowed
        publish(access, ready, ready ? nil : problem)
    }

    /// Keeps trying, so that access that is turned on later is picked up.
    private func load() {
        guard loading == nil else { return }
        publish(.checking, false, "Waiting for HomeKit.")
        loading = Task {
            while !Task.isCancelled {
                do {
                    try await homeKit.load()
                    isLoaded = true
                    publish(.allowed, true, nil)
                    return
                } catch {
                    let message = homeKit.message(error)
                    problem = message
                    publish(homeKit.access(), false, message)
                }
                do { try await homeKit.pause() } catch { return }
            }
        }
    }
}
