import OSLog
import SwiftUI
import UIKit

@main
struct HelperApp: App {
    @UIApplicationDelegateAdaptor(HelperAppDelegate.self) private var delegate

    init() {
        // Before UIKit makes the window, so that it never shows.
        HelperWindow.concealEveryWindow()
    }

    var body: some Scene {
        WindowGroup {
            // HomeKit has refused calls while the helper had no window on screen,
            // so there is one, which nobody can see or click. iMCP's Settings show the helper's status.
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
                .onAppear { HelperWindow.shrinkAndConceal() }
                .task { HelperRuntime.shared.start() }
        }
        .windowResizability(.contentSize)
    }
}

/// Starts the XPC listener when the process launches.
/// launchd starts the helper on iMCP's first XPC message, possibly in the background,
/// and the window, which used to start everything, can appear much later or not at all.
final class HelperAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Task { @MainActor in HelperRuntime.shared.start() }
        return true
    }
}

@MainActor
final class HelperRuntime {
    static let shared = HelperRuntime()

    private let homeKit = HomeKitBackend()
    /// The backend that XPC calls reach: HomeKit, after the helper's window is on screen.
    private lazy var backend = WindowEnsuringBackend(base: homeKit) { await HelperWindow.ensureOnScreen() }
    private var listener: HelperXPCListener?
    private var homeKitLoad: Task<Void, Never>?
    /// What `status()` over XPC reports.
    private let published = HelperPublishedStatus()
    private let log = Logger.service("helper")

    func start() {
        if listener == nil {
            do {
                let listener = try HelperXPCListener(backend: backend, status: published)
                listener.resume()
                self.listener = listener
            } catch {
                // Without a listener iMCP can't ask, and says that the helper didn't answer.
                log.error("iMCP Helper failed: \(homeErrorMessage(error), privacy: .public)")
            }
        }
        loadHomeKit()
    }

    /// Loads HomeKit, and keeps trying, so that access allowed later is picked up.
    /// The reason that it isn't ready goes into the status that iMCP's Settings show.
    private func loadHomeKit() {
        guard homeKitLoad == nil else { return }
        homeKitLoad = Task {
            published.set(ready: false, detail: "Waiting for HomeKit access.")
            while !Task.isCancelled {
                do {
                    try await homeKit.store.ensureLoaded()
                    published.set(ready: true, detail: nil)
                    log.info("HomeKit is ready.")
                    return
                } catch {
                    published.set(ready: false, detail: homeErrorMessage(error))
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}
