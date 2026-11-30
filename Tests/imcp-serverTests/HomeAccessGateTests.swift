import XCTest

@MainActor
final class HomeAccessGateTests: XCTestCase {
    /// Stands in for HomeKit and records what the gate does with it.
    @MainActor
    private final class FakeHomeKit {
        /// How many attempts to load fail before one works.
        var failures = 0
        var access = HomeAccess.checking
        private(set) var loads = 0
        private(set) var published: [HomeAccess] = []
        private(set) var isReady = false
        private(set) var detail: String?

        func gate(_ defaults: UserDefaults) -> HomeAccessGate {
            HomeAccessGate(
                defaults: defaults,
                homeKit: .init(
                    load: {
                        self.loads += 1
                        if self.loads <= self.failures { throw HomeError("Not authorized.") }
                    },
                    access: { self.access },
                    message: { "\($0)" },
                    pause: {}
                ),
                publish: { access, ready, detail in
                    self.published.append(access)
                    self.isReady = ready
                    self.detail = detail
                }
            )
        }
    }

    private func defaults() throws -> UserDefaults {
        try XCTUnwrap(TestDefaults.suite(named: "HomeAccessGateTests-\(UUID().uuidString)"))
    }

    /// Loading HomeKit is what makes macOS ask, so a start of the helper must not do it by itself.
    func testNothingLoadsUntilThePersonAsksAndTheRequestSurvivesARestart() async throws {
        let defaults = try defaults()
        let first = FakeHomeKit()
        let gate = first.gate(defaults)
        gate.start()
        gate.accessChanged()
        XCTAssertNil(gate.loading)
        XCTAssertEqual(first.loads, 0)
        XCTAssertEqual(first.published, [.notRequested])
        XCTAssertFalse(HomeAccessGate.isRequested(in: defaults))

        gate.request()
        gate.request()
        await gate.loading?.value
        XCTAssertEqual(first.loads, 1)
        XCTAssertEqual(first.published, [.notRequested, .checking, .allowed])
        XCTAssertTrue(first.isReady)

        let restarted = FakeHomeKit()
        let later = restarted.gate(defaults)
        later.start()
        await later.loading?.value
        XCTAssertEqual(restarted.loads, 1)
        XCTAssertEqual(restarted.published, [.checking, .allowed])
    }

    func testKeepsTryingAndReportsWhyUntilHomeKitLoads() async throws {
        let homeKit = FakeHomeKit()
        homeKit.failures = 2
        homeKit.access = .denied
        let gate = homeKit.gate(try defaults())
        gate.request()
        await gate.loading?.value
        XCTAssertEqual(homeKit.published, [.checking, .denied, .denied, .allowed])
        XCTAssertNil(homeKit.detail)

        // Access can be turned off after HomeKit loaded.
        gate.accessChanged()
        XCTAssertEqual(homeKit.published.last, .denied)
        XCTAssertFalse(homeKit.isReady)
    }
}
