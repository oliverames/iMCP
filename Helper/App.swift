import Foundation
import OSLog

/// iMCP Helper shows nothing. It never starts a UIKit application,
/// so it has no scene, window, or Dock icon.
/// launchd starts it for its Mach service, and it answers iMCP over XPC until launchd ends it.
@main
enum HelperMain {
    @MainActor
    static func main() {
        HelperRuntime.shared.start()
        // HomeKit's callbacks and the main actor's work arrive on the main run loop, which this never leaves.
        RunLoop.main.run()
    }
}

@MainActor
final class HelperRuntime {
    static let shared = HelperRuntime()

    private let homeKit = HomeKitBackend()
    /// What `status()` over XPC reports.
    private let published = HelperPublishedStatus()
    private var listener: HelperXPCListener?
    private let log = Logger.service("helper")

    func start() {
        let gate = makeHomeAccessGate()
        homeKit.store.onAccessChange = { [weak gate] in gate?.accessChanged() }
        // Before the listener, so that the first status that iMCP reads is right.
        gate.start()
        do {
            // The listener keeps the gate, which asks for Home access when iMCP says that the person did.
            let listener = try HelperXPCListener(backend: homeKit, status: published) { await gate.request() }
            listener.resume()
            self.listener = listener
        } catch {
            // Without a listener iMCP can't ask, and says that the helper didn't answer.
            log.error("iMCP Helper failed: \(homeErrorMessage(error), privacy: .public)")
        }
    }

    /// Loads HomeKit once the person has asked for Home access in iMCP.
    private func makeHomeAccessGate() -> HomeAccessGate {
        let store = homeKit.store
        let published = published
        return HomeAccessGate(
            defaults: .standard,
            homeKit: .init(
                load: { try await store.ensureLoaded() },
                access: { store.access },
                message: { homeErrorMessage($0) }
            ),
            publish: { access, ready, detail in published.set(access: access, ready: ready, detail: detail) }
        )
    }
}
