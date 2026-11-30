import OSLog
import UIKit

/// Keeps iMCP Helper's one window on screen, where nobody can see or click it.
///
/// HomeKit refused calls from a helper with no window.
/// Others have reported refusals while an app was hidden, minimized, or had no window,
/// and success while its window was open behind other windows.
/// So the window stays open and counts as on screen,
/// but `WindowConcealment` keeps it fully transparent and out of reach.
/// Whether HomeKit accepts such a window isn't confirmed.
/// This code never asks to activate the app or take focus.
/// UIKit on Mac Catalyst can't see the AppKit state, so this reads and changes it
/// through the Objective-C runtime, like the rest of the helper's AppKit calls.
@MainActor
enum HelperWindow {
    private static let log = Logger.service("helper.window")
    /// Set once UIKit has launched. Before that, there is no window to look for or open.
    private static var hasLaunched = false
    /// The attempt in progress, which later calls join, so that together they open one window at most.
    private static var attempt: Task<Void, Never>?
    private static var concealedClasses: Set<String> = []

    /// Conceals every window that AppKit makes from now on, including one opened again.
    static func concealEveryWindow() {
        // `UINSWindow` is Mac Catalyst's window class, which can override what `NSWindow` does.
        for name in ["NSWindow", "UINSWindow"] where !concealedClasses.contains(name) {
            if let windowClass = NSClassFromString(name) {
                WindowConcealment.install(on: windowClass)
                concealedClasses.insert(name)
            } else {
                log.error("Can't find \(name, privacy: .public) to conceal the helper's window.")
            }
        }
    }

    static func applicationDidLaunch() {
        // Again, in case a window class wasn't loaded yet. UIKit hasn't made the window.
        concealEveryWindow()
        hasLaunched = true
    }

    /// Returns whether the helper has a window scene, after trying to put its window on screen.
    static func ensureScene() async -> Bool {
        await ensureOnScreen()
        // `UIApplication.shared` doesn't exist before launch.
        return hasLaunched && UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
    }

    /// Restores whatever hides the window, and waits briefly for a new window to appear.
    static func ensureOnScreen() async {
        if let attempt { return await attempt.value }
        let task = Task {
            await restore()
            attempt = nil
        }
        attempt = task
        await task.value
    }

    /// Makes the window as small as Mac Catalyst allows, and conceals the ones that exist.
    static func shrinkAndConceal() {
        for scene in UIApplication.shared.connectedScenes {
            let restrictions = (scene as? UIWindowScene)?.sizeRestrictions
            restrictions?.minimumSize = CGSize(width: 1, height: 1)
            restrictions?.maximumSize = CGSize(width: 1, height: 1)
            restrictions?.allowsFullScreen = false
        }
        for window in windows { WindowConcealment.conceal(window) }
    }

    private static func restore() async {
        if hasLaunched && presence().actions.isEmpty { return }
        // At launch UIKit is still making the window, so wait for it before asking for one.
        await waitForWindow(tenths: 20)
        guard hasLaunched else { return }
        let actions = presence().actions
        if !actions.isEmpty {
            log.info("Showing the helper's window: \(String(describing: actions), privacy: .public)")
            for action in actions { perform(action) }
            // A scene or window needs a moment before HomeKit sees it.
            await waitForWindow(tenths: 10)
        }
        shrinkAndConceal()
    }

    private static func perform(_ action: HelperPresence.Action) {
        switch action {
        case .unhide: _ = application?.perform(NSSelectorFromString("unhideWithoutActivation"))
        case .restoreMinimizedWindow:
            for window in windows where flag(window, "isMiniaturized") {
                _ = window.perform(NSSelectorFromString("deminiaturize:"), with: nil)
            }
        case .openWindow:
            // Reuses the closed window's session, so the helper doesn't collect windows.
            UIApplication.shared.requestSceneSessionActivation(
                UIApplication.shared.openSessions.first,
                userActivity: nil,
                options: nil
            ) { error in
                log.error("Can't open the helper's window: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func waitForWindow(tenths: Int) async {
        for _ in 0 ..< tenths where !(hasLaunched && presence().visibleWindows > 0) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func presence() -> HelperPresence {
        // Only windows that can be the main window count: the helper also has utility windows.
        let documents = windows.filter { flag($0, "canBecomeMainWindow") }
        return HelperPresence(
            isHidden: application.map { flag($0, "isHidden") } ?? false,
            visibleWindows: documents.filter { flag($0, "isVisible") && !flag($0, "isMiniaturized") }.count,
            minimizedWindows: documents.filter { flag($0, "isMiniaturized") }.count
        )
    }

    private static var application: NSObject? {
        (NSClassFromString("NSApplication") as AnyObject?)?
            .perform(NSSelectorFromString("sharedApplication"))?
            .takeUnretainedValue() as? NSObject
    }

    private static var windows: [NSObject] {
        application?.value(forKey: "windows") as? [NSObject] ?? []
    }

    private static func flag(_ object: NSObject, _ key: String) -> Bool {
        (object.value(forKey: key) as? NSNumber)?.boolValue ?? false
    }
}
