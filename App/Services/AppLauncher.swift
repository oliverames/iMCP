import AppKit
import Foundation
import OSLog

private let log = Logger.service("launcher")

/// What ``AppLauncher`` asks of macOS, which tests replace.
protocol AppLaunching: Sendable {
    /// Whether the app is running.
    func isRunning(_ bundleID: String) async -> Bool
    /// Opens the app hidden and in the background, and leaves it out of Recent Items.
    /// Returns once the app can receive Apple events.
    func launchHidden(_ bundleID: String) async throws
    /// Whether the person is using the app: it is in front, or it is no longer hidden.
    func isInUse(_ bundleID: String) async -> Bool
    /// Asks the app to quit, as its Quit menu item does, and returns once it has gone
    /// or has had a while to. Never forces it.
    func quit(_ bundleID: String) async
}

/// Opens the apps that tools need, only while a tool call needs them, and closes them afterwards.
///
/// A tool that sends Apple events to an app holds the app for the length of the call
/// (``withApp(_:_:)``). If the app isn't running, the launcher opens it hidden,
/// without bringing it forward, and remembers that iMCP opened it.
/// When the last hold ends, the launcher waits for a grace period,
/// so a burst of calls doesn't open the app again each time,
/// and then asks the app to quit.
///
/// The launcher never quits an app that was running before iMCP needed it,
/// an app the person has started using since (it is in front or no longer hidden),
/// or an app whose busy check says it is still working, such as Music while it plays.
/// It never changes the windows of an app it didn't open.
actor AppLauncher {
    static let shared = AppLauncher()

    /// How long an app that iMCP opened stays open after the last call that needed it.
    static let defaultGracePeriod: Duration = .seconds(45)

    /// Whether an app is still doing something that quitting it would stop.
    typealias BusyCheck = @Sendable () async -> Bool

    private struct Entry {
        /// The calls that need the app now.
        var holds = 0
        /// Whether iMCP opened the app, which is the only case in which it closes it.
        var launchedByIMCP = false
        /// The launch in progress, which concurrent calls wait for.
        var launch: Task<Void, Error>?
        /// The quit that waits out the grace period.
        var pendingQuit: Task<Void, Never>?
        /// The quit that was sent, until the app has gone.
        var closing: Task<Void, Never>?
    }

    private let workspace: any AppLaunching
    private let gracePeriod: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var entries: [String: Entry] = [:]
    private var busyChecks: [String: BusyCheck] = [:]

    init(
        workspace: any AppLaunching = LiveAppWorkspace(),
        gracePeriod: Duration = AppLauncher.defaultGracePeriod,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.workspace = workspace
        self.gracePeriod = gracePeriod
        self.sleep = sleep
    }

    /// Runs `body` with the app open, opening it hidden first if it isn't running.
    nonisolated func withApp<T>(_ bundleID: String, _ body: () async throws -> T) async throws -> T {
        try await acquire(bundleID)
        do {
            let result = try await body()
            await release(bundleID)
            return result
        } catch {
            await release(bundleID)
            throw error
        }
    }

    /// Keeps an app that iMCP opened from quitting while `check` returns true.
    /// The launcher asks again after each grace period.
    func setBusyCheck(_ check: BusyCheck?, for bundleID: String) {
        busyChecks[bundleID] = check
    }

    /// Starts a hold on the app, opening it hidden if it isn't running.
    /// Every call must be matched by ``release(_:)``.
    func acquire(_ bundleID: String) async throws {
        // An app that is closing finishes first, so this call opens it again
        // rather than sending events to an app on its way out.
        if let closing = entries[bundleID]?.closing { await closing.value }
        var entry = entries[bundleID, default: Entry()]
        entry.holds += 1
        entry.pendingQuit?.cancel()
        entry.pendingQuit = nil
        entries[bundleID] = entry

        do {
            if let launch = entry.launch {
                try await launch.value
                return
            }
            guard !(await workspace.isRunning(bundleID)) else { return }
            // Another call may have started a launch while this one checked.
            if let launch = entries[bundleID]?.launch {
                try await launch.value
                return
            }
            let workspace = self.workspace
            let launch = Task { [weak self] in
                try await workspace.launchHidden(bundleID)
                await self?.markLaunched(bundleID)
            }
            entries[bundleID]?.launch = launch
            defer { entries[bundleID]?.launch = nil }
            try await launch.value
        } catch {
            await release(bundleID)
            throw error
        }
    }

    private func markLaunched(_ bundleID: String) {
        if entries[bundleID] == nil {
            entries[bundleID] = Entry()
        }
        entries[bundleID]?.launchedByIMCP = true
        log.notice("Opened \(bundleID, privacy: .public) hidden for a tool call")
        if entries[bundleID]?.holds == 0 {
            entries[bundleID]?.pendingQuit?.cancel()
            entries[bundleID]?.pendingQuit = Task { await self.quitWhenIdle(bundleID) }
        }
    }

    /// Ends a hold. When none remain and iMCP opened the app,
    /// the app quits after the grace period unless another call needs it first.
    func release(_ bundleID: String) async {
        guard var entry = entries[bundleID], entry.holds > 0 else { return }
        entry.holds -= 1
        defer { entries[bundleID] = entry }
        guard entry.holds == 0, entry.launchedByIMCP else { return }
        entry.pendingQuit?.cancel()
        entry.pendingQuit = Task { await self.quitWhenIdle(bundleID) }
    }

    /// Whether iMCP opened the app and still means to close it. For tests and logging.
    func isTracking(_ bundleID: String) -> Bool {
        entries[bundleID]?.launchedByIMCP ?? false
    }

    /// The number of calls that hold the app now. For tests.
    func holds(on bundleID: String) -> Int {
        entries[bundleID]?.holds ?? 0
    }

    /// Asks every app that iMCP opened to quit, now, for when iMCP itself quits.
    /// The checks are the grace-period quit's: an app the person is using stays open,
    /// and so does one whose busy check says it is working. Calls that still hold an app
    /// end with iMCP, so holds don't keep it open. Never forces an app to quit.
    func quitAppsIMCPOpened() async {
        let opened = entries.filter { $0.value.launchedByIMCP }.map(\.key)
        for bundleID in opened {
            entries[bundleID]?.pendingQuit?.cancel()
        }
        let workspace = self.workspace
        var closers: [Task<Void, Never>] = []
        for bundleID in opened {
            guard await workspace.isRunning(bundleID) else {
                forget(bundleID)
                continue
            }
            if await workspace.isInUse(bundleID) {
                log.notice("Leaving \(bundleID, privacy: .public) open: the person is using it")
                forget(bundleID)
                continue
            }
            if let isBusy = busyChecks[bundleID], await isBusy() {
                log.notice("Leaving \(bundleID, privacy: .public) open: it is busy")
                forget(bundleID)
                continue
            }
            forget(bundleID)
            log.notice("Closing \(bundleID, privacy: .public), which iMCP opened, as iMCP quits")
            closers.append(Task { await workspace.quit(bundleID) })
        }
        for closer in closers { await closer.value }
    }

    private func quitWhenIdle(_ bundleID: String) async {
        while true {
            do {
                try await sleep(gracePeriod)
            } catch {
                return
            }
            guard !Task.isCancelled, let entry = entries[bundleID], entry.holds == 0, entry.launchedByIMCP else {
                return
            }
            guard await workspace.isRunning(bundleID) else {
                // The person quit it, or it quit on its own.
                forget(bundleID)
                return
            }
            if await workspace.isInUse(bundleID) {
                log.notice("Leaving \(bundleID, privacy: .public) open: the person is using it")
                forget(bundleID)
                return
            }
            if let isBusy = busyChecks[bundleID], await isBusy() {
                // Ask again after another grace period.
                continue
            }
            // A call may have started during the checks above.
            guard !Task.isCancelled, entries[bundleID]?.holds == 0 else { return }
            forget(bundleID)
            log.notice("Closing \(bundleID, privacy: .public), which iMCP opened")
            let workspace = self.workspace
            let closing = Task { await workspace.quit(bundleID) }
            entries[bundleID]?.closing = closing
            await closing.value
            entries[bundleID]?.closing = nil
            return
        }
    }

    private func forget(_ bundleID: String) {
        entries[bundleID]?.launchedByIMCP = false
        entries[bundleID]?.pendingQuit = nil
    }
}

/// The launcher's view of this Mac, through `NSWorkspace` and `NSRunningApplication`.
struct LiveAppWorkspace: AppLaunching {
    struct NotInstalled: LocalizedError {
        let bundleID: String
        var errorDescription: String? { "The app \(bundleID) isn't installed on this Mac." }
    }

    func isRunning(_ bundleID: String) async -> Bool {
        await MainActor.run { !Self.instances(of: bundleID).isEmpty }
    }

    /// How the app is opened: in the background, hidden, out of Recent Items, and without asking the person anything.
    static func openConfiguration() -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        return configuration
    }

    /// How long after a launch the app is kept out of view, counted in checks a quarter second apart.
    static let guardChecks = 40

    /// Whether a launched app needs hiding again: it is running and in view.
    static func needsHiding(isTerminated: Bool, isHidden: Bool) -> Bool {
        !isTerminated && !isHidden
    }

    func launchHidden(_ bundleID: String) async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw NotInstalled(bundleID: bundleID)
        }
        let previous = await MainActor.run { NSWorkspace.shared.frontmostApplication }
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: Self.openConfiguration())
        // Some apps show their window, and take the front, once they have launched, whatever the
        // configuration asked, and that can happen while iMCP still waits for the launch to finish.
        // So the guard starts now, and runs for guardChecks checks: it hides the app and gives the front back
        // to the app that had it.
        Task { @MainActor in
            for _ in 0 ..< Self.guardChecks {
                if app.isTerminated { return }
                if app.isActive, let previous, previous != app, !previous.isTerminated {
                    previous.activate()
                }
                if Self.needsHiding(isTerminated: app.isTerminated, isHidden: app.isHidden) { app.hide() }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // Apple events wait for an app that is still starting, but only so long.
        for _ in 0 ..< 40 {
            if await MainActor.run(body: { app.isFinishedLaunching }) { break }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    func isInUse(_ bundleID: String) async -> Bool {
        await MainActor.run {
            Self.instances(of: bundleID).contains { $0.isActive || !$0.isHidden }
        }
    }

    func quit(_ bundleID: String) async {
        let apps = await MainActor.run { Self.instances(of: bundleID) }
        await MainActor.run {
            for app in apps { app.terminate() }
        }
        for _ in 0 ..< 40 {
            if await MainActor.run(body: { apps.allSatisfy(\.isTerminated) }) { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    @MainActor
    private static func instances(of bundleID: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
    }
}

extension NSAppleScript {
    /// Runs a script that sends Apple events to the app `bundleID`,
    /// with the app held open by `launcher` for the length of the script.
    ///
    /// A `tell application` block opens an app that isn't running, in view of the person.
    /// Going through here opens it hidden instead, and closes it afterwards when iMCP opened it.
    static func execute(
        _ source: String,
        calling subroutine: Subroutine? = nil,
        in bundleID: String,
        launcher: AppLauncher = .shared,
        beforeSending: @escaping @Sendable () throws -> Void = {}
    ) async throws -> NSAppleEventDescriptor {
        try await launcher.withApp(bundleID) {
            try await execute(source, calling: subroutine, beforeSending: beforeSending)
        }
    }
}
