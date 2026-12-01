import Foundation
import XCTest

/// These tests use a stand-in for `NSWorkspace` and a sleep that only ends when a test says so,
/// so nothing real opens or quits.
final class AppLauncherTests: XCTestCase {
    func testAnAppIsOpenedInTheBackgroundHiddenAndWithoutPrompts() {
        let configuration = LiveAppWorkspace.openConfiguration()
        XCTAssertFalse(configuration.activates)
        XCTAssertTrue(configuration.hides)
        XCTAssertFalse(configuration.addsToRecentItems)
        XCTAssertFalse(configuration.promptsUserIfNeeded)
    }

    func testALaunchedAppIsHiddenAgainOnlyWhileItIsInView() {
        XCTAssertTrue(LiveAppWorkspace.needsHiding(isTerminated: false, isHidden: false))
        XCTAssertFalse(LiveAppWorkspace.needsHiding(isTerminated: false, isHidden: true))
        XCTAssertFalse(LiveAppWorkspace.needsHiding(isTerminated: true, isHidden: false))
    }

    private let app = "com.example.Music"

    func testOpensHiddenForACallAndQuitsAfterTheGracePeriod() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        let ranWhileOpen = try await launcher.withApp(app) { await workspace.isRunning(app) }

        XCTAssertTrue(ranWhileOpen)
        let launches = await workspace.launches
        XCTAssertEqual(launches, [app])
        let tracking = await launcher.isTracking(app)
        XCTAssertTrue(tracking)
        await waitUntil { sleeper.waiting == 1 }
        let quitsBefore = await workspace.quits
        XCTAssertTrue(quitsBefore.isEmpty, "Nothing quits before the grace period ends")

        sleeper.fire()

        await waitUntil { await workspace.quits == [self.app] }
        let stillTracking = await launcher.isTracking(app)
        XCTAssertFalse(stillTracking)
    }

    func testNeverOpensOrQuitsAnAppThatWasAlreadyRunning() async throws {
        let workspace = FakeWorkspace(running: [app])
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        try await launcher.withApp(app) {}
        try await launcher.withApp(app) {}

        let launches = await workspace.launches
        XCTAssertTrue(launches.isEmpty)
        let tracking = await launcher.isTracking(app)
        XCTAssertFalse(tracking)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sleeper.waiting, 0, "No quit is scheduled for an app the person opened")
        let quits = await workspace.quits
        XCTAssertTrue(quits.isEmpty)
    }

    func testConcurrentCallsOpenTheAppOnceAndItQuitsAfterTheLast() async throws {
        let workspace = FakeWorkspace(holdsLaunches: true)
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        async let first: Void = launcher.acquire(app)
        async let second: Void = launcher.acquire(app)
        await waitUntil { await workspace.isLaunchWaiting }
        await workspace.finishLaunch()
        _ = try await (first, second)

        let launches = await workspace.launches
        XCTAssertEqual(launches, [app], "Two calls at once open the app once")
        let holds = await launcher.holds(on: app)
        XCTAssertEqual(holds, 2)

        await launcher.release(app)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sleeper.waiting, 0, "The app stays open while another call holds it")

        await launcher.release(app)
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()
        await waitUntil { await workspace.quits == [self.app] }
    }

    func testACallDuringTheGracePeriodKeepsTheAppOpenWithoutOpeningItAgain() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        try await launcher.withApp(app) {}
        await waitUntil { sleeper.waiting == 1 }

        try await launcher.acquire(app)
        await waitUntil { sleeper.waiting == 0 }
        let quitsDuringHold = await workspace.quits
        XCTAssertTrue(quitsDuringHold.isEmpty)

        await launcher.release(app)
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()
        await waitUntil { await workspace.quits == [self.app] }
        let launches = await workspace.launches
        XCTAssertEqual(launches, [app])
    }

    func testLeavesTheAppOpenWhenThePersonStartsUsingIt() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        try await launcher.withApp(app) {}
        await workspace.setInUse(app)
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()

        await waitUntil { await !launcher.isTracking(self.app) }
        let quits = await workspace.quits
        XCTAssertTrue(quits.isEmpty)
    }

    func testABusyAppStaysOpenUntilItIsDone() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)
        let busy = LockedFlag(true)
        await launcher.setBusyCheck({ busy.value }, for: app)

        try await launcher.withApp(app) {}
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()

        // Still playing: the launcher waits another grace period.
        await waitUntil { sleeper.waiting == 1 }
        let quitsWhileBusy = await workspace.quits
        XCTAssertTrue(quitsWhileBusy.isEmpty)

        busy.value = false
        sleeper.fire()
        await waitUntil { await workspace.quits == [self.app] }
    }

    func testQuittingIMCPClosesOnlyTheAppsItOpenedThatAreIdle() async throws {
        let idle = "com.example.Idle", held = "com.example.Held", inUse = "com.example.InUse"
        let busy = "com.example.Busy", personsOwn = "com.example.Own"
        let workspace = FakeWorkspace(running: [personsOwn])
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)
        await launcher.setBusyCheck({ true }, for: busy)

        for id in [idle, inUse, busy, personsOwn] { try await launcher.withApp(id) {} }
        try await launcher.acquire(held)
        await workspace.setInUse(inUse)

        await launcher.quitAppsIMCPOpened()

        let quits = await workspace.quits
        XCTAssertEqual(Set(quits), [idle, held], "A held app ends with iMCP; in-use, busy and the person's own stay")
        let tracked = await launcher.isTracking(idle)
        XCTAssertFalse(tracked)
        let stillOpen = await workspace.running
        XCTAssertEqual(stillOpen, [inUse, busy, personsOwn])
    }

    func testForgetsAnAppThatThePersonQuit() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)

        try await launcher.withApp(app) {}
        await workspace.personQuits(app)
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()

        await waitUntil { await !launcher.isTracking(self.app) }
        let quits = await workspace.quits
        XCTAssertTrue(quits.isEmpty)
    }

    func testAFailedLaunchEndsTheHold() async throws {
        let workspace = FakeWorkspace(failsLaunches: true)
        let launcher = AppLauncher(workspace: workspace, sleep: ManualSleeper().sleep)

        do {
            try await launcher.withApp(app) { XCTFail("The call doesn't run without the app") }
            XCTFail("The launch error reaches the caller")
        } catch is FakeWorkspace.LaunchFailed {}

        let holds = await launcher.holds(on: app)
        XCTAssertEqual(holds, 0)
        let tracking = await launcher.isTracking(app)
        XCTAssertFalse(tracking)
    }

    func testTheCallsErrorStillEndsTheHold() async throws {
        let workspace = FakeWorkspace()
        let sleeper = ManualSleeper()
        let launcher = AppLauncher(workspace: workspace, sleep: sleeper.sleep)
        struct Failure: Error {}

        do {
            try await launcher.withApp(app) { throw Failure() }
            XCTFail("The call's error reaches the caller")
        } catch is Failure {}

        let holds = await launcher.holds(on: app)
        XCTAssertEqual(holds, 0)
        await waitUntil { sleeper.waiting == 1 }
        sleeper.fire()
        await waitUntil { await workspace.quits == [self.app] }
    }

    private func waitUntil(
        _ condition: @escaping () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0 ..< 300 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for a condition", file: file, line: line)
    }
}

/// Stands in for `NSWorkspace`: apps "run" in a set, and nothing real opens.
private actor FakeWorkspace: AppLaunching {
    struct LaunchFailed: Error {}

    private(set) var running: Set<String>
    private(set) var launches: [String] = []
    private(set) var quits: [String] = []
    private var inUse: Set<String> = []
    private let holdsLaunches: Bool
    private let failsLaunches: Bool
    private var launchGate: CheckedContinuation<Void, Never>?

    init(running: Set<String> = [], holdsLaunches: Bool = false, failsLaunches: Bool = false) {
        self.running = running
        self.holdsLaunches = holdsLaunches
        self.failsLaunches = failsLaunches
    }

    var isLaunchWaiting: Bool { launchGate != nil }

    func isRunning(_ bundleID: String) -> Bool { running.contains(bundleID) }

    func launchHidden(_ bundleID: String) async throws {
        launches.append(bundleID)
        if failsLaunches { throw LaunchFailed() }
        if holdsLaunches {
            await withCheckedContinuation { launchGate = $0 }
        }
        running.insert(bundleID)
    }

    func finishLaunch() {
        launchGate?.resume()
        launchGate = nil
    }

    func isInUse(_ bundleID: String) -> Bool { inUse.contains(bundleID) }

    func quit(_ bundleID: String) {
        quits.append(bundleID)
        running.remove(bundleID)
    }

    func setInUse(_ bundleID: String) { inUse.insert(bundleID) }

    func personQuits(_ bundleID: String) { running.remove(bundleID) }
}

/// A sleep that ends only when the test calls ``fire()``, or when its task is cancelled.
private final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    var waiting: Int { lock.withLock { waiters.count } }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                register(continuation, id: id)
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func register(_ continuation: CheckedContinuation<Void, Error>, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            waiters[id] = continuation
        }
    }

    private func cancel(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    /// Ends every sleep in progress.
    func fire() {
        let ending = lock.withLock {
            let all = waiters
            waiters = [:]
            return all
        }
        for continuation in ending.values { continuation.resume() }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool

    init(_ value: Bool) { stored = value }

    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
