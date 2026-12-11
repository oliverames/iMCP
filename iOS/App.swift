import BackgroundTasks
import OSLog
import SwiftUI
import UIKit

@main
struct MobileApp: App {
    @UIApplicationDelegateAdaptor(MobileAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connection = PhoneConnection.shared
    @StateObject private var approvals = PhoneApprovals.shared
    @StateObject private var activity = PhoneActivityStore.shared
    @State private var backgroundGraceTask: Task<Void, Never>?

    var body: some Scene {
        WindowGroup {
            RootView(connection: connection, approvals: approvals, activity: activity)
                .onOpenURL { url in
                    // A pairing link opened from the Mac, for example through AirDrop. Any app or page
                    // can open one, so it only asks; nothing is dialled until the person confirms.
                    guard let code = MobilePairingCode(url: url) else { return }
                    connection.requestPairing(code)
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                backgroundGraceTask?.cancel()
                backgroundGraceTask = nil
                activity.loadIfNeeded()
                connection.start()
                Task { await PhoneBackend.shared.syncAll() }
                // Keep Siri's copy of the Mac's notes and contacts current.
                Task { try? await MacEntityIndex.refresh() }
            case .background:
                MobileAppDelegate.scheduleRefresh()
                // Stay connected for iOS's short grace period, so the Mac can still reach
                // an approval that arrives as the person leaves the app.
                backgroundGraceTask?.cancel()
                backgroundGraceTask = Task {
                    await BackgroundWork.run("Stay reachable for approvals") {
                        try? await Task.sleep(for: .seconds(25))
                    }
                    guard !Task.isCancelled else { return }
                    if UIApplication.shared.applicationState != .active { connection.stop() }
                }
            default: break
            }
        }
    }
}

final class MobileAppDelegate: NSObject, UIApplicationDelegate {
    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "app")
    static var refreshIdentifier: String { (Bundle.main.bundleIdentifier ?? "imcp.ios") + ".sync" }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        PhoneApprovals.shared.configureNotifications()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshIdentifier, using: nil) { task in
            Self.handleRefresh(task)
        }
        // HealthKit relaunches the app for background delivery;
        // its observer queries must be registered before launch finishes.
        Task { await PhoneBackend.shared.startBackgroundDelivery() }
        return true
    }

    /// Asks iOS to wake the app later to collect changes and send them to the Mac.
    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log.error("Couldn't schedule a background refresh: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func handleRefresh(_ task: BGTask) {
        scheduleRefresh()
        final class CompletionOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func finish(_ task: BGTask, success: Bool) {
                let shouldFinish = lock.withLock { () -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldFinish { task.setTaskCompleted(success: success) }
            }
        }
        let completion = CompletionOnce()
        let work = Task {
            await PhoneBackend.shared.syncAll()
            let flushed = await PhoneConnection.shared.flush()
            completion.finish(task, success: flushed)
        }
        task.expirationHandler = {
            work.cancel()
            completion.finish(task, success: false)
        }
    }
}
