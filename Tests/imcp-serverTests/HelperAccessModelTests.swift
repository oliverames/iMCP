import CoreServices
import XCTest

@MainActor
final class HelperAccessModelTests: XCTestCase {
    /// Stands in for macOS and iMCP Helper, and records what the model asks of them.
    @MainActor
    private final class Fake {
        var helperState = HomeHelperLocator.State.registered
        var states: [EnginePermission: PermissionState] = [:]
        /// What a permission becomes when it's asked for.
        var answer = PermissionState.granted
        var requestError: Error?
        var refreshError: Error?
        var restartError: Error?
        var duringRestart: (() async -> Void)?
        private(set) var requests: [String] = []
        let defaults: UserDefaults

        init() throws {
            defaults = try XCTUnwrap(TestDefaults.suite(named: "HelperAccessModelTests-\(UUID().uuidString)"))
        }

        func model(_ engine: HelperEngine = .notes) -> HelperAccessModel {
            HelperAccessModel(
                engine: engine,
                client: .init(
                    permissionState: { self.states[$0] ?? .granted },
                    requestPermission: { permission in
                        self.requests.append("ask \(permission.name)")
                        if let error = self.requestError { throw error }
                        self.states[permission] = self.answer
                    },
                    helperState: { self.helperState },
                    refreshTools: {
                        self.requests.append("tools")
                        if let error = self.refreshError { throw error }
                    },
                    register: { self.requests.append("register") },
                    restart: {
                        self.requests.append("restart")
                        await self.duringRestart?()
                        if let error = self.restartError {
                            self.helperState = .notRegistered
                            throw error
                        }
                    }
                ),
                defaults: defaults
            )
        }
    }

    func testEachEngineListsWhatItNeeds() async throws {
        let fake = try Fake()
        for (engine, names) in [
            (HelperEngine.notes, ["Full Disk Access", "Notes Automation", "Speech Recognition"]),
            (.reminders, ["Full Disk Access", "Reminders", "Reminders Automation"]),
            (.mail, ["Full Disk Access", "Mail Automation"]),
        ] {
            let model = fake.model(engine)
            await model.check()
            XCTAssertEqual(model.rows.map(\.permission.name), names)
        }
        XCTAssertEqual(
            HelperEngine.allCases.map(\.rawValue),
            [EngineCatalog.notesEngine, EngineCatalog.remindersEngine, EngineCatalog.mailEngine]
        )
    }

    func testAPermissionThatIsNotAllowedHasAButtonThatCanAllowIt() throws {
        let pane = "x-apple.systempreferences:com.apple.preference.security?"
        let permissions: [(EnginePermission, String)] = [
            (.fullDiskAccess, "Privacy_AllFiles"), (.reminders, "Privacy_Reminders"),
            (.automation(.notes), "Privacy_Automation"), (.speechRecognition, "Privacy_SpeechRecognition"),
        ]
        for (permission, anchor) in permissions {
            let url = try XCTUnwrap(URL(string: pane + anchor))
            XCTAssertNil(HelperAccessModel.Row(permission: permission, state: .granted).action)
            XCTAssertEqual(HelperAccessModel.Row(permission: permission, state: .denied).action, .openSettings(url))
            // System Settings doesn't list what nothing asked for yet, so iMCP asks.
            XCTAssertEqual(HelperAccessModel.Row(permission: permission, state: .notDetermined).action, .allow)
        }
        XCTAssertEqual(HelperAccessModel.Row(permission: .automation(.notes), state: .notChecked).action, .allow)
    }

    func testReadsWhatMacOSAnswersForAutomation() {
        XCTAssertEqual(PermissionState(automationStatus: noErr), .granted)
        XCTAssertEqual(PermissionState(automationStatus: OSStatus(errAEEventNotPermitted)), .denied)
        XCTAssertEqual(PermissionState(automationStatus: OSStatus(errAEEventWouldRequireUserConsent)), .notDetermined)
        XCTAssertEqual(PermissionState(automationStatus: OSStatus(procNotFound)), .notChecked)
        XCTAssertNil(PermissionState(automationStatus: -50))
    }

    func testAllowAsksAndShowsTheAnswer() async throws {
        let fake = try Fake()
        fake.states[.automation(.notes)] = .notChecked
        fake.answer = .denied
        let model = fake.model()
        await model.check()
        XCTAssertEqual(fake.requests, [], "Checking asks for nothing and doesn't start the helper.")

        await model.allow(.automation(.notes))
        XCTAssertEqual(fake.requests, ["ask Notes Automation"])
        XCTAssertEqual(model.rows.first { $0.permission == .automation(.notes) }?.state, .denied)

        fake.requestError = EngineError("Notes isn't installed.")
        await model.allow(.automation(.notes))
        XCTAssertEqual(model.note, HelperAccessModel.Note(text: "Notes isn't installed.", isError: true))
    }

    /// A request registers the helper and can open Login Items.
    func testSendsNothingToAHelperThatIsNotRegistered() async throws {
        for state in [HomeHelperLocator.State.notRegistered, .needsApproval, .notBundled] {
            let fake = try Fake()
            fake.helperState = state
            let model = fake.model()
            await model.refresh()
            XCTAssertEqual(fake.requests, [], "\(state)")
            XCTAssertNotNil(model.note, "\(state)")
        }
    }

    func testARefreshThatFailsSaysWhy() async throws {
        let fake = try Fake()
        let model = fake.model()
        let failures: [(any Error, String)] = [
            (EngineError("It exited."), "Couldn't list the tools. It exited."),
            (HomeService.SetupError.notReady("HomeKit detail"), "iMCP Helper isn't answering."),
        ]
        for (error, message) in failures {
            fake.refreshError = error
            await model.refresh()
            XCTAssertEqual(model.note, HelperAccessModel.Note(text: message, isError: true))
        }
        // Coming back to iMCP keeps the message; a refresh that works clears it.
        await model.check()
        XCTAssertNotNil(model.note)
        fake.refreshError = nil
        await model.refresh()
        XCTAssertNil(model.note)
    }

    func testAsksForARestartAfterFullDiskAccessIsAllowed() async throws {
        let fake = try Fake()
        fake.states[.fullDiskAccess] = .denied
        let model = fake.model()
        await model.check()
        XCTAssertEqual(model.note?.text, "In Full Disk Access, turn on iMCP. Then restart iMCP Helper.")

        // macOS can reopen iMCP after the grant, so a new model still asks.
        fake.states[.fullDiskAccess] = .granted
        let reopened = fake.model()
        await reopened.check()
        XCTAssertEqual(reopened.note?.text, "Restart iMCP Helper to apply Full Disk Access.")

        await reopened.restart()
        XCTAssertNil(reopened.note)
        XCTAssertEqual(fake.requests, ["restart", "tools"])
        XCTAssertFalse(fake.model().needsRestart)
    }

    func testAFailedRestartSaysWhy() async throws {
        let fake = try Fake()
        fake.restartError = HomeService.SetupError.registrationFailed("Launch denied.")
        let model = fake.model()
        await model.restart()
        XCTAssertEqual(model.helperState, .notRegistered)
        let message = "iMCP couldn't register iMCP Helper: Launch denied."
        XCTAssertEqual(model.note, HelperAccessModel.Note(text: message, isError: true))
        XCTAssertEqual(fake.requests, ["restart"])
    }

    func testOneActionRunsAtATime() async throws {
        let fake = try Fake()
        let model = fake.model()
        fake.duringRestart = { await model.refresh() }
        await model.restart()
        XCTAssertEqual(fake.requests, ["restart", "tools"])
        XCTAssertFalse(model.isWorking)
    }
}

@MainActor
final class HomeKitStatusModelTests: XCTestCase {
    private func reply(_ ready: Bool, _ detail: String? = nil) -> HomeXPCStatus {
        HomeXPCStatus(protocolVersion: HomeHelperIdentity.protocolVersion, homeKitReady: ready, detail: detail)
    }

    func testWaitsForHomeKitToLoad() async {
        var replies = [reply(false, "Waiting for HomeKit access."), reply(true)]
        let model = HomeKitStatusModel(
            client: .init(status: { replies.removeFirst() }, restart: {}, pause: {})
        )
        await model.check()
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(replies.isEmpty)
    }

    func testShowsWhyHomeKitIsNotReadyAndRestartAsksAgain() async {
        var current = reply(false, "HomeKit access is not authorized.")
        var reads = 0
        var restarts = 0
        let model = HomeKitStatusModel(
            client: .init(
                status: {
                    reads += 1
                    return current
                },
                restart: { restarts += 1 },
                pause: {}
            ),
            attempts: 3
        )
        await model.check()
        XCTAssertEqual(model.status, .notReady("HomeKit access is not authorized."))
        XCTAssertEqual(reads, 3)

        current = reply(true)
        await model.restart()
        XCTAssertEqual(restarts, 1)
        XCTAssertEqual(model.status, .ready)
    }

    func testAHelperThatDoesNotAnswerIsNotAskedAgain() async {
        var reads = 0
        let model = HomeKitStatusModel(
            client: .init(
                status: {
                    reads += 1
                    throw HomeService.SetupError.notReady("it didn't answer.")
                },
                restart: {},
                pause: {}
            )
        )
        await model.check()
        XCTAssertEqual(model.status, .notReady("iMCP Helper isn't answering."))
        XCTAssertEqual(reads, 1)
    }
}
