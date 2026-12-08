import Sparkle
import SwiftUI
import UserNotifications

/// Starts iMCP.
///
/// Fork only: upstream's `--screenshots` mode is left out, because it drives upstream's Settings views.
/// The fork's Settings has its own Debug captures in `App/Debug`.
@main
enum Main {
    @MainActor static func main() {
        App.main()
    }
}

struct App: SwiftUI.App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var serverController = ServerController()
    @AppStorage("isEnabled") private var isEnabled = true
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    // `startingUpdater: true` makes this the sole owner of update checking
    // for the app's lifetime.
    // Without it (or without ever constructing an updater at all),
    // the SUFeedURL / SUPublicEDKey keys in Info.plist are inert
    // and installs never learn about newer releases,
    // no matter how long they run.
    // Fork only: iMCP Pro follows its own feed on GitHub Releases (oliverames/imcp-pro), signed with its own key.
    // Debug builds don't check, so a development build is never replaced by a release. Neither do builds that carry
    // the dev bootstrap: they hold engines that the public release leaves out.
    #if DEBUG
        private static let checksForUpdates = false
    #else
        private static let checksForUpdates = !DevBootstrapSecrets.isConfigured
    #endif
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: App.checksForUpdates,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    init() {
        #if DEBUG
            // Live check of the private Notes tools; exits before any service starts.
            NotesPrivateSelfTest.runAndExitIfRequested()
        #endif
    }

    private func installMenuBar() {
        MenuBarController.shared.install(serverController: serverController, updater: updaterController.updater)
    }

    var body: some Scene {
        @Bindable var appDelegate = appDelegate

        // The menu bar item is `MenuBarController`'s status item, because a `MenuBarExtra` window has
        // corners that are rounder than a native menu's. This never-inserted scene only carries the
        // app-level handlers below.
        MenuBarExtra("iMCP", systemImage: "circle", isInserted: .constant(false)) {
            EmptyView()
        }
        .onChange(of: isEnabled, initial: true) { _, isEnabled in
            installMenuBar()
            MenuBarController.shared.updateIcon(isOn: isEnabled)
        }
        .onChange(of: isEnabled) { _, isEnabled in
            // The panel's content isn't alive while it is closed, and the Setup Assistant changes this too.
            Task { await serverController.setEnabled(isEnabled) }
        }
        .onChange(of: showMenuBarExtra) { _, showMenuBarExtra in
            appDelegate.isMenuBarExtraInserted = showMenuBarExtra
        }
        .onChange(of: appDelegate.isMenuBarExtraInserted, initial: true) { _, inserted in
            installMenuBar()
            MenuBarController.shared.setVisible(inserted)
        }
        .onChange(of: appDelegate.shouldOpenSettings, initial: true) { _, shouldOpenSettings in
            guard shouldOpenSettings else { return }
            appDelegate.shouldOpenSettings = false
            SettingsWindowController.shared.configure(
                serverController: serverController,
                appDelegate: appDelegate,
                updater: updaterController.updater
            )
            SettingsWindowController.shared.show()
        }
        .onChange(of: appDelegate.shouldCheckOnboarding, initial: true) { _, shouldCheck in
            guard shouldCheck else { return }
            appDelegate.shouldCheckOnboarding = false
            SettingsWindowController.shared.configure(
                serverController: serverController,
                appDelegate: appDelegate,
                updater: updaterController.updater
            )
            #if DEBUG
                if SettingsSnapshot.runIfRequested(
                    serverController: serverController,
                    updater: updaterController.updater
                ) {
                    return
                }
                if OnboardingSnapshot.runIfRequested(
                    serverController: serverController,
                    isEnabled: $isEnabled,
                    updater: updaterController.updater
                ) {
                    return
                }
            #endif
            let defaults = UserDefaults.standard
            let hasSeen = defaults.bool(forKey: OnboardingGate.seenDefaultsKey)
            let hasTrusted =
                !serverController.trustedClients.isEmpty || !serverController.oauthConnections.grants.isEmpty
            let hasConnected = !serverController.activePublicURLs.isEmpty
            let hasServiceBeyondDefaults = serverController.computedServiceConfigs.contains {
                $0.name != "Maps" && $0.name != "Utilities" && $0.binding.wrappedValue
            }
            if OnboardingGate.shouldOpenAutomatically(
                hasSeenOnboarding: hasSeen,
                hasTrustedClient: hasTrusted,
                hasConnectedBefore: hasConnected,
                hasServiceOnBeyondDefaults: hasServiceBeyondDefaults
            ) {
                OnboardingWindowController.shared.present(
                    serverController: serverController,
                    isEnabled: $isEnabled
                )
            }
        }

        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    SettingsWindowController.shared.show()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}

@Observable
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var shouldOpenSettings = false
    var shouldCheckOnboarding = false
    // System removal must not overwrite the user's saved preference.
    var isMenuBarExtraInserted =
        UserDefaults.standard.object(forKey: "showMenuBarExtra") as? Bool ?? true

    func applicationDidFinishLaunching(_ notification: Notification) {
        shouldCheckOnboarding = true
        DockPresence.shared.start()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([ConnectionNotificationContent.category])
        #if DEBUG
            // Live check of the private Reminders tools; see App/Debug/RemindersPrivateSelfTest.swift.
            if ProcessInfo.processInfo.arguments.contains("--reminders-private-selftest") {
                Task.detached {
                    let report = await RemindersPrivateSelfTest.run()
                    print("RPSELFTEST-BEGIN\n\(report)\nRPSELFTEST-END")
                    fflush(stdout)
                    exit(0)
                }
                return
            }
        #endif
        // An unset preference defaults to showing the menu bar item.
        if UserDefaults.standard.object(forKey: "showMenuBarExtra") as? Bool == false {
            shouldOpenSettings = true
        }
    }

    /// Opens the paragraph links that iMCP made, which arrive from wherever the person clicked one.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where NotesParagraphLinks.isLink(url) {
            Task { @MainActor in
                do {
                    if let refusal = NotesParagraphLinkTools.clickRefusal(defaults: .standard) {
                        throw NotesParagraphLinks.failure("unavailable", refusal)
                    }
                    // Any web page can hold a link, so a click changes a note only while changes are allowed.
                    _ = try await NotesParagraphLinkService.shared.open(
                        url.absoluteString,
                        mayRepair: NotesWriteTools.writesEnabled(in: .standard)
                    )
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "iMCP Pro couldn't open the paragraph"
                    alert.informativeText = error.localizedDescription
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            }
        }
    }

    /// Handles the buttons on a connection banner, and a click on the banner itself.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = ConnectionNotificationAction(actionIdentifier: response.actionIdentifier)
        let info = response.notification.request.content.userInfo
        let key = info[ConnectionNotificationContent.clientKeyInfoKey] as? String
        let name = info[ConnectionNotificationContent.clientTitleInfoKey] as? String
        await MainActor.run {
            switch action {
            case .mute:
                guard let key else { return }
                var muted = MutedConnectionApps.load()
                muted.mute(key, name: name ?? key)
                muted.save()
            case .showSettings:
                UserDefaults.standard.set(SettingsPane.clients.rawValue, forKey: "settingsPane")
                SettingsWindowController.shared.show()
            case .none:
                break
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Reopening the app must work even when the menu bar item is absent.
        shouldOpenSettings = true
        return false
    }
}

/// Shows iMCP in the Dock, with its menu bar, while a Settings, Setup Assistant or other titled window is open,
/// and goes back to the menu bar alone when the last one closes.
///
/// The menu bar panel and alerts are not titled windows, so they never put the app in the Dock.
@MainActor
final class DockPresence {
    static let shared = DockPresence()

    private var observers: [any NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
        ]
        for name in names {
            observers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification ? note.object as? NSWindow : nil
                    MainActor.assumeIsolated { self?.update(excluding: closing) }
                }
            )
        }
    }

    /// Whether a window that people use is open. A minimized window still counts, so it stays reachable.
    private func hasAppWindow(excluding closing: NSWindow?) -> Bool {
        NSApp.windows.contains { window in
            window !== closing
                && window.styleMask.contains(.titled)
                && !(window is NSPanel)
                && (window.isVisible || window.isMiniaturized)
        }
    }

    private func update(excluding closing: NSWindow?) {
        let wantsDock = hasAppWindow(excluding: closing)
        let current = NSApp.activationPolicy()
        if wantsDock, current != .regular {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        } else if !wantsDock, current != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
