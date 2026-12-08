import XCTest

final class RemoteApprovalTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [RemoteApprovalOutcome] = []
        var all: [RemoteApprovalOutcome] { lock.withLock { values } }
        func add(_ outcome: RemoteApprovalOutcome) { lock.withLock { values.append(outcome) } }
    }

    private let clock = Clock()
    private let outcomes = Outcomes()

    private func makeBroker() -> ApprovalBroker {
        let clock = self.clock
        return ApprovalBroker(isPaired: { $0 == "phone" }, now: { clock.now })
    }

    private func request(_ id: String = "r1", lifetime: TimeInterval = 60) -> RemoteApprovalRequest {
        RemoteApprovalRequest(
            id: id,
            kind: .send,
            title: "Send Message",
            details: ["To: +1 555 0100"],
            body: "Hello",
            expiresAt: clock.now.addingTimeInterval(lifetime)
        )
    }

    private func open(_ broker: ApprovalBroker, _ request: RemoteApprovalRequest) {
        let outcomes = self.outcomes
        broker.open(request) { outcomes.add($0) }
    }

    func testFirstAnswerWinsWhenThePhoneAnswersFirst() {
        let broker = makeBroker()
        open(broker, request())
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .approve), from: "phone"), .accepted)
        XCTAssertEqual(outcomes.all, [.approved])
        // The Mac's own answer comes second and finds nothing to withdraw.
        XCTAssertFalse(broker.withdraw("r1"))
    }

    func testFirstAnswerWinsWhenTheMacAnswersFirst() {
        let broker = makeBroker()
        open(broker, request())
        XCTAssertTrue(broker.withdraw("r1"))
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .approve), from: "phone"), .unknownRequest)
        XCTAssertEqual(outcomes.all, [])
    }

    func testAnswerAfterExpiryIsIgnoredAndExpiryDenies() {
        let broker = makeBroker()
        open(broker, request(lifetime: 30))
        clock.advance(31)
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .approve), from: "phone"), .unknownRequest)
        XCTAssertEqual(outcomes.all, [.expired])
        XCTAssertFalse(outcomes.all.contains(.approved))
        XCTAssertEqual(outcomes.all.map(\.isApproved), [false])
    }

    func testUnknownAndReplayedIDsAreRejected() {
        let broker = makeBroker()
        open(broker, request())
        XCTAssertEqual(broker.receive(.init(id: "other", decision: .approve), from: "phone"), .unknownRequest)
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .deny), from: "phone"), .accepted)
        // The same answer again, or the opposite one, has nothing left to resolve.
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .deny), from: "phone"), .unknownRequest)
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .approve), from: "phone"), .unknownRequest)
        XCTAssertEqual(outcomes.all, [.denied])
    }

    func testAnswerFromUnpairedDeviceIsRejectedAndLeavesTheRequestOpen() {
        let broker = makeBroker()
        open(broker, request())
        XCTAssertEqual(broker.receive(.init(id: "r1", decision: .approve), from: "stranger"), .unpairedDevice)
        XCTAssertEqual(outcomes.all, [])
        XCTAssertEqual(broker.pending().map(\.id), ["r1"])
    }

    func testPhoneKeepsAnAnswerUntilTheMacAcknowledgesIt() {
        let inbox = ApprovalInbox(now: { self.clock.now })
        _ = inbox.sync(pending: [request()], ack: [])
        XCTAssertTrue(inbox.answer("r1", .approve))
        XCTAssertFalse(inbox.answer("r1", .deny), "An answer works once")
        XCTAssertEqual(inbox.visible(), [])
        // The Mac didn't get the first reply, so the answer is offered again.
        XCTAssertEqual(inbox.sync(pending: [request()], ack: []).answers, [.init(id: "r1", decision: .approve)])
        XCTAssertEqual(inbox.sync(pending: [], ack: ["r1"]).answers, [])
        XCTAssertFalse(inbox.hasUndeliveredAnswers)
    }

    @MainActor
    func testPhoneAnswerClosesTheMacWindowAndWorksOnce() {
        var bindings = PhoneApprovalBindings()
        let id = bindings.register("key")
        var resolved: [RemoteApprovalOutcome] = []
        var closed = 0
        XCTAssertTrue(
            bindings.answer(
                key: "key",
                id: id,
                outcome: .approved,
                resolve: { resolved.append($0) },
                closeWindow: { closed += 1 }
            )
        )
        XCTAssertEqual(resolved, [.approved])
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(
            bindings.answer(
                key: "key",
                id: id,
                outcome: .approved,
                resolve: { resolved.append($0) },
                closeWindow: { closed += 1 }
            )
        )
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(closed, 1)
    }

    @MainActor
    func testLateAnswerForAnEarlierRequestCannotResolveALaterOneWithTheSameKey() {
        var bindings = PhoneApprovalBindings()
        let first = bindings.register("key")
        let second = bindings.register("key")
        var resolved: [RemoteApprovalOutcome] = []
        var closed = 0
        XCTAssertFalse(
            bindings.answer(
                key: "key",
                id: first,
                outcome: .approved,
                resolve: { resolved.append($0) },
                closeWindow: { closed += 1 }
            )
        )
        XCTAssertEqual(resolved, [])
        XCTAssertEqual(closed, 0, "A stale answer must not close the newer window")
        // A request the Mac already withdrew can't be answered either.
        XCTAssertEqual(bindings.remove("key"), second)
        XCTAssertFalse(
            bindings.answer(
                key: "key",
                id: second,
                outcome: .approved,
                resolve: { resolved.append($0) },
                closeWindow: { closed += 1 }
            )
        )
        XCTAssertEqual(resolved, [])
    }

    func testMobileListenerEnablesForPairedDeviceWhenApprovalsAreEnabled() throws {
        let suite = "RemoteApprovalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Health and Alarms are off, approveOnIPhone is unset (defaults to true).
        XCTAssertFalse(MobileService.isAnyServiceEnabled(defaults: defaults, hasPairedDevice: false))
        XCTAssertTrue(MobileService.isAnyServiceEnabled(defaults: defaults, hasPairedDevice: true))

        // Turning off Approve on iPhone disables the listener unless Health or Alarms is on.
        defaults.set(false, forKey: RemoteApprovals.defaultsKey)
        XCTAssertFalse(MobileService.isAnyServiceEnabled(defaults: defaults, hasPairedDevice: true))

        defaults.set(true, forKey: "healthEnabled")
        XCTAssertTrue(MobileService.isAnyServiceEnabled(defaults: defaults, hasPairedDevice: false))
    }

    // MARK: - Full access from the phone

    private func oauthRequest(scope: String) -> OAuthApprovalRequest {
        OAuthApprovalRequest(
            id: "a",
            clientName: "App",
            redirectHost: "example.com",
            usesMetadataDocument: false,
            redirectsToThisMac: false,
            requestedScope: scope
        )
    }

    func testThePhoneSettingStartsOffAndNeedsAnExplicitChoice() throws {
        let suite = "RemoteApprovalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(RemoteApprovals.allowsFullAccess(in: defaults))
        defaults.set(true, forKey: RemoteApprovals.fullAccessDefaultsKey)
        XCTAssertTrue(RemoteApprovals.allowsFullAccess(in: defaults))
        XCTAssertEqual(RemoteApprovals.fullAccessDefaultsKey, "iPhoneApprovalsGrantFullAccess")
    }

    func testPhoneApprovalIsReadOnlyWhileTheSettingIsOff() {
        let request = oauthRequest(scope: "mcp")
        XCTAssertFalse(request.offersFullAccessOnPhone(allowsFullAccess: false))
        XCTAssertEqual(
            request.phoneDecision(for: .approved, code: "123456", allowsFullAccess: false),
            .approved(readOnly: true, code: "123456")
        )
        // Even a full-access answer is read-only: the Mac checks the setting again when the answer arrives.
        XCTAssertEqual(
            request.phoneDecision(for: .approvedFullAccess, code: "123456", allowsFullAccess: false),
            .approved(readOnly: true, code: "123456")
        )
        XCTAssertEqual(request.phoneDecision(for: .denied, code: nil, allowsFullAccess: false), .denied)
        XCTAssertEqual(request.phoneDecision(for: .expired, code: nil, allowsFullAccess: false), .denied)
    }

    func testPhoneCanGrantFullAccessOnlyWhenTheSettingIsOnAndTheAppDidNotAskForReadOnly() {
        let full = oauthRequest(scope: "mcp mcp:write")
        XCTAssertTrue(full.offersFullAccessOnPhone(allowsFullAccess: true))
        XCTAssertEqual(
            full.phoneDecision(for: .approved, code: "123456", allowsFullAccess: true),
            .approved(readOnly: true, code: "123456")
        )
        XCTAssertEqual(
            full.phoneDecision(for: .approvedFullAccess, code: "123456", allowsFullAccess: true),
            .approved(readOnly: false, code: "123456")
        )

        let readOnly = oauthRequest(scope: "mcp:read")
        XCTAssertFalse(readOnly.offersFullAccessOnPhone(allowsFullAccess: true))
        XCTAssertEqual(
            readOnly.phoneDecision(for: .approvedFullAccess, code: "123456", allowsFullAccess: true),
            .approved(readOnly: true, code: "123456")
        )
    }

    func testAPhoneApprovalWithoutACodeNeverApprovesASignIn() throws {
        let request = oauthRequest(scope: "mcp mcp:write")
        for outcome in [RemoteApprovalOutcome.approved, .approvedFullAccess] {
            XCTAssertEqual(request.phoneDecision(for: outcome, code: nil, allowsFullAccess: true), .denied)
            XCTAssertEqual(request.phoneDecision(for: outcome, code: "", allowsFullAccess: true), .denied)
        }
        // An older phone's answer has no code field, and decodes without one.
        let json = Data(#"{"id":"r","decision":"approve"}"#.utf8)
        let old = try JSONDecoder().decode(RemoteApprovalAnswer.self, from: json)
        XCTAssertNil(old.code)
    }

    func testTheCodeTypedOnThePhoneReachesTheMacWithTheAnswer() {
        let inbox = ApprovalInbox(now: { self.clock.now })
        var signIn = request("s1")
        signIn.kind = .oauth
        _ = inbox.sync(pending: [signIn, request("r2")], ack: [])
        XCTAssertTrue(inbox.answer("s1", .approve, code: "123456"))
        XCTAssertTrue(inbox.answer("r2", .deny, code: "999999"))
        let answers = inbox.sync(pending: [signIn, request("r2")], ack: []).answers
        XCTAssertEqual(
            answers,
            [.init(id: "r2", decision: .deny), .init(id: "s1", decision: .approve, code: "123456")]
        )

        let broker = makeBroker()
        let received = LockedCodes()
        broker.open(signIn) { outcome, code in received.add(outcome, code) }
        XCTAssertEqual(broker.receive(answers[1], from: "phone"), .accepted)
        XCTAssertEqual(received.all.map { $0.0 }, [.approved])
        XCTAssertEqual(received.all.map { $0.1 }, ["123456"])
    }

    private final class LockedCodes: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(RemoteApprovalOutcome, String?)] = []
        var all: [(RemoteApprovalOutcome, String?)] { lock.withLock { values } }
        func add(_ outcome: RemoteApprovalOutcome, _ code: String?) { lock.withLock { values.append((outcome, code)) } }
    }

    func testBrokerOnlyAcceptsFullAccessForARequestThatOfferedIt() {
        let broker = makeBroker()
        open(broker, request("plain"))
        XCTAssertEqual(broker.receive(.init(id: "plain", decision: .approveFull), from: "phone"), .accepted)
        var offering = request("offer")
        offering.offersFullAccess = true
        open(broker, offering)
        XCTAssertEqual(broker.receive(.init(id: "offer", decision: .approveFull), from: "phone"), .accepted)
        XCTAssertEqual(outcomes.all, [.approved, .approvedFullAccess])
        XCTAssertTrue(RemoteApprovalOutcome.approvedFullAccess.isApproved)
    }

    func testAnOlderRequestWithoutTheFieldStillDecodes() throws {
        let json = #"{"id":"r","kind":"oauth","title":"t","details":[],"expiresAt":0}"#
        let decoded = try JSONDecoder().decode(RemoteApprovalRequest.self, from: Data(json.utf8))
        XCTAssertNil(decoded.offersFullAccess)
    }
}
