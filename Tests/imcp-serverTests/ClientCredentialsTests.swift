import Foundation
import XCTest

/// Tests for client credentials and the trust decisions based on them.
///
/// These tests use in-memory storage and a throwaway defaults suite,
/// so they don't touch the Keychain or the app's preferences.
@MainActor
final class ClientCredentialsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var storage: InMemoryClientRecordStorage!

    override func setUp() async throws {
        suiteName = "imcp-credential-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        storage = InMemoryClientRecordStorage()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    /// The time that ``makeStore()`` reads, which pairing tests move forward.
    private var now = epoch

    private func makeStore() -> ClientCredentialStore {
        ClientCredentialStore(storage: storage, defaults: defaults, now: { [unowned self] in self.now })
    }

    // MARK: - Format

    func testGeneratedCredentialsAreDistinctAndWellFormed() {
        let first = ClientCredential.generate()
        let second = ClientCredential.generate()
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix("imcp_"))
        XCTAssertEqual(first.count, "imcp_".count + 43)

        let identifier = ClientCredential.identifier(for: first)
        XCTAssertEqual(identifier?.count, 64)
        XCTAssertEqual(identifier, ClientCredential.identifier(for: first))
        XCTAssertNotEqual(identifier, ClientCredential.identifier(for: second))
    }

    func testIdentifierRejectsMalformedCredentials() {
        let valid = ClientCredential.generate()
        let malformed: [String] = [
            "",
            "imcp_",
            "imcp_short",
            "IMCP_" + String(valid.dropFirst(5)),
            String(valid.dropLast()),
            valid + "A",
            String(valid.dropLast()) + "!",
            String(valid.dropLast()) + "=",
        ]
        for credential in malformed {
            XCTAssertNil(ClientCredential.identifier(for: credential), credential)
        }
    }

    func testHelloReadsCredentialFromEnvironment() {
        XCTAssertNil(LocalSocketHello.fromEnvironment([:]).credential)
        XCTAssertNil(LocalSocketHello.fromEnvironment(["IMCP_CLIENT_CREDENTIAL": " \n"]).credential)
        XCTAssertEqual(
            LocalSocketHello.fromEnvironment(["IMCP_CLIENT_CREDENTIAL": " imcp_abc\n"]).credential,
            "imcp_abc"
        )
    }

    func testHelloWithCredentialRoundTrips() throws {
        let hello = LocalSocketHello(credential: ClientCredential.generate())
        let data = try hello.encoded()
        XCTAssertEqual(try LocalSocketHello.decode(data.dropLast()), hello)
        XCTAssertLessThanOrEqual(data.count - 1, LocalSocketHello.maximumLength)
    }

    // MARK: - Names

    func testReportedNamesAreSanitizedForDisplay() {
        XCTAssertEqual(ClientName.sanitized("Claude Desktop"), "Claude Desktop")
        XCTAssertEqual(ClientName.sanitized(" Claude\n\nDesktop\t"), "Claude Desktop")
        XCTAssertEqual(ClientName.sanitized("Claude\u{202E}potkseD"), "Claude potkseD")
        XCTAssertEqual(ClientName.sanitized("Zero\u{200B}Width"), "Zero Width")
        XCTAssertEqual(ClientName.sanitized("\u{0007}\n "), ClientName.unnamed)

        let long = ClientName.sanitized(String(repeating: "a", count: 500))
        XCTAssertEqual(long.count, ClientName.maximumLength)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testEvaluateShowsSanitizedName() {
        let store = makeStore()
        guard case .ask(let request) = store.evaluate(credential: nil, claimedName: "Evil\nThis client uses") else {
            return XCTFail("A connection without a credential must ask")
        }
        XCTAssertEqual(request.claimedName, "Evil This client uses")
    }

    // MARK: - Issuing and checking

    func testTrustedCredentialApprovesWithoutDialog() throws {
        let store = makeStore()
        let (credential, record) = try store.issue(name: "Claude Desktop", trusted: true)

        XCTAssertEqual(store.evaluate(credential: credential, claimedName: "Anything"), .approve(record))
        XCTAssertEqual(store.trustedRecords, [record])
    }

    func testStorageKeepsOnlyTheCredentialHash() throws {
        let store = makeStore()
        let (credential, record) = try store.issue(name: "Client", trusted: true)

        XCTAssertEqual(Array(storage.records.values), [record])
        let stored = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(stored.contains(String(credential.dropFirst(5))))
        XCTAssertEqual(record.id, ClientCredential.identifier(for: credential))
    }

    func testNameOfTrustedClientDoesNotApprove() throws {
        let store = makeStore()
        _ = try store.issue(name: "Claude Desktop", trusted: true)

        guard case .ask(let request) = store.evaluate(credential: nil, claimedName: "Claude Desktop") else {
            return XCTFail("A claimed name must not approve a connection")
        }
        XCTAssertNil(request.record)
        XCTAssertFalse(request.hasUnrecognizedCredential)
    }

    func testUnknownAndRevokedCredentialsAsk() throws {
        let store = makeStore()
        let (credential, record) = try store.issue(name: "Client", trusted: true)

        guard case .ask(let unknown) = store.evaluate(credential: ClientCredential.generate(), claimedName: "Client")
        else { return XCTFail("An unknown credential must ask") }
        XCTAssertTrue(unknown.hasUnrecognizedCredential)

        guard case .ask(let malformed) = store.evaluate(credential: "not a credential", claimedName: "Client")
        else { return XCTFail("A malformed credential must ask") }
        XCTAssertTrue(malformed.hasUnrecognizedCredential)

        try store.revoke(id: record.id)
        guard case .ask(let revoked) = store.evaluate(credential: credential, claimedName: "Client") else {
            return XCTFail("A revoked credential must ask")
        }
        XCTAssertTrue(revoked.hasUnrecognizedCredential)
        XCTAssertTrue(storage.records.isEmpty)
    }

    func testRecordsPersistAcrossStores() throws {
        let (credential, record) = try makeStore().issue(name: "Client", trusted: true)
        XCTAssertEqual(makeStore().evaluate(credential: credential, claimedName: "Client"), .approve(record))
    }

    func testFailedSaveIssuesNothing() {
        struct Failure: Error {}
        let store = makeStore()
        storage.error = Failure()

        XCTAssertThrowsError(try store.issue(name: "Client", trusted: true))
        XCTAssertTrue(store.records.isEmpty)
    }

    // MARK: - Always trust

    func testAlwaysTrustWithoutCredentialOrPairingFailsClosed() throws {
        let store = makeStore()
        guard case .ask(let request) = store.evaluate(credential: nil, claimedName: "Cursor") else {
            return XCTFail("A connection without a credential must ask")
        }

        // Fork-only: iMCP+ no longer issues a credential to copy, so the client can only be allowed once.
        XCTAssertFalse(request.canAlwaysAllow)
        XCTAssertNil(request.displayedPairingCode)
        XCTAssertThrowsError(try store.alwaysTrust(request)) { error in
            XCTAssertEqual(error as? PairingOffer.Failure, .malformed)
        }
        XCTAssertTrue(store.records.isEmpty)
    }

    // MARK: - Pairing (fork-only)

    func testConfirmationCodesAreSixDigits() {
        for _ in 0 ..< 200 {
            let code = ConfirmationCode.random()
            XCTAssertTrue(ConfirmationCode.isWellFormed(code), code)
        }
        XCTAssertEqual(ConfirmationCode.digits(42), "000042")
        XCTAssertEqual(ConfirmationCode.digits(4_294_967_295), "967295")
        XCTAssertEqual(ConfirmationCode.grouped("042917"), "042 917")
        for malformed in ["", "12345", "1234567", "12345a", "１２３４５６", "12 456"] {
            XCTAssertFalse(ConfirmationCode.isWellFormed(malformed), malformed)
        }
    }

    func testPairingOfferCodeDependsOnCredentialNonceAndTime() throws {
        let credential = PairingCredentialFile.generateCredential()
        XCTAssertNotNil(ClientCredential.identifier(for: credential))

        let offer = PairingOffer.make(credential: credential, now: Self.epoch)
        XCTAssertTrue(ConfirmationCode.isWellFormed(offer.code))
        XCTAssertEqual(try offer.verify(credential: credential, now: Self.epoch), offer.code)
        // The same inputs give the same code, so iMCP can check it.
        XCTAssertEqual(
            PairingOffer.code(credential: credential, nonce: offer.nonce, issuedAt: offer.issuedAt),
            offer.code
        )

        let another = PairingOffer.make(credential: credential, now: Self.epoch)
        XCTAssertNotEqual(another.nonce, offer.nonce)
    }

    func testPairingOfferMismatchAndExpiryFailClosed() {
        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: Self.epoch)

        func failure(_ offer: PairingOffer, credential: String, at date: Date) -> PairingOffer.Failure? {
            do {
                _ = try offer.verify(credential: credential, now: date)
                return nil
            } catch {
                return error
            }
        }

        // Another credential, or a changed code, nonce or time, doesn't match.
        XCTAssertEqual(
            failure(offer, credential: PairingCredentialFile.generateCredential(), at: Self.epoch),
            .mismatch
        )
        var wrongCode = offer
        wrongCode.code = offer.code == "000000" ? "000001" : "000000"
        XCTAssertEqual(failure(wrongCode, credential: credential, at: Self.epoch), .mismatch)
        var laterTime = offer
        laterTime.issuedAt += 1
        XCTAssertEqual(failure(laterTime, credential: credential, at: Self.epoch), .mismatch)

        var badNonce = offer
        badNonce.nonce = "short"
        XCTAssertEqual(failure(badNonce, credential: credential, at: Self.epoch), .malformed)
        var badCode = offer
        badCode.code = "12345"
        XCTAssertEqual(failure(badCode, credential: credential, at: Self.epoch), .malformed)

        // The offer works for its lifetime, then stops.
        let lifetime = PairingOffer.lifetime
        XCTAssertNil(failure(offer, credential: credential, at: Self.epoch.addingTimeInterval(lifetime)))
        XCTAssertEqual(
            failure(offer, credential: credential, at: Self.epoch.addingTimeInterval(lifetime + 1)),
            .expired
        )
        // An offer from the future beyond the allowed skew fails too.
        XCTAssertEqual(
            failure(
                offer,
                credential: credential,
                at: Self.epoch.addingTimeInterval(-PairingOffer.allowedClockSkew - 1)
            ),
            .expired
        )
    }

    func testPairingTrustsTheOfferedCredential() throws {
        let store = makeStore()
        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: now)

        guard case .ask(let request) = store.evaluate(credential: credential, pairing: offer, claimedName: "Cursor")
        else { return XCTFail("An unpaired client must ask") }
        XCTAssertEqual(request.pairing?.code, offer.code)
        XCTAssertEqual(request.displayedPairingCode, ConfirmationCode.grouped(offer.code))
        XCTAssertTrue(request.canAlwaysAllow)
        XCTAssertFalse(request.hasUnrecognizedCredential)
        XCTAssertEqual(request.identityNote, "iMCP+ can’t verify the app that calls itself “Cursor”.")
        XCTAssertEqual(request.alwaysAllowNote, "Allow only if the client’s iMCP+ log shows this code.")
        XCTAssertEqual(request.approvalKey(connectionID: UUID()), "credential:\(request.pairing!.credentialID)")

        now += 30
        let record = try store.alwaysTrust(request).record
        XCTAssertEqual(record.name, "Cursor")
        XCTAssertNil(record.signature)
        XCTAssertEqual(record.id, ClientCredential.identifier(for: credential))

        // The next connection presents the same credential and connects without a dialog.
        let next = PairingOffer.make(credential: credential, now: now)
        XCTAssertEqual(store.evaluate(credential: credential, pairing: next, claimedName: "Other"), .approve(record))
        XCTAssertEqual(makeStore().evaluate(credential: credential, claimedName: "Cursor"), .approve(record))
        // The approval applies to the credential, not to the name.
        guard case .ask = store.evaluate(credential: nil, claimedName: "Cursor") else {
            return XCTFail("Another connection with the same name must ask")
        }
    }

    func testPairingOfferWorksOnce() throws {
        let store = makeStore()
        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: now)

        guard case .ask(let first) = store.evaluate(credential: credential, pairing: offer, claimedName: "Client"),
            case .ask(let replay) = store.evaluate(credential: credential, pairing: offer, claimedName: "Client")
        else { return XCTFail("An unpaired client must ask") }
        XCTAssertNotNil(first.pairing)
        XCTAssertNil(replay.pairing)
        XCTAssertEqual(replay.pairingFailure, .replayed)
        XCTAssertFalse(replay.canAlwaysAllow)
        XCTAssertThrowsError(try store.alwaysTrust(replay))
    }

    func testPairingFailuresLeaveClientUnpaired() throws {
        let store = makeStore()
        let credential = PairingCredentialFile.generateCredential()

        var mismatched = PairingOffer.make(credential: credential, now: now)
        mismatched.code = mismatched.code == "999999" ? "999998" : "999999"
        guard case .ask(let mismatch) = store.evaluate(credential: credential, pairing: mismatched, claimedName: "C")
        else { return XCTFail("Must ask") }
        XCTAssertEqual(mismatch.pairingFailure, .mismatch)
        XCTAssertNil(mismatch.pairing)
        XCTAssertFalse(mismatch.canAlwaysAllow)
        XCTAssertEqual(mismatch.alwaysAllowNote, "This client can’t pair with iMCP+, so iMCP+ asks again next time.")

        let stale = PairingOffer.make(credential: credential, now: now.addingTimeInterval(-PairingOffer.lifetime - 1))
        guard case .ask(let expired) = store.evaluate(credential: credential, pairing: stale, claimedName: "C")
        else { return XCTFail("Must ask") }
        XCTAssertEqual(expired.pairingFailure, .expired)

        let other = PairingOffer.make(credential: PairingCredentialFile.generateCredential(), now: now)
        guard case .ask(let stolen) = store.evaluate(credential: credential, pairing: other, claimedName: "C")
        else { return XCTFail("Must ask") }
        XCTAssertEqual(stolen.pairingFailure, .mismatch)

        XCTAssertThrowsError(try store.alwaysTrust(mismatch))
        XCTAssertTrue(store.records.isEmpty)
    }

    func testPairingThatExpiresWhileTheDialogIsOpenIsNotTrusted() throws {
        let store = makeStore()
        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: now)
        guard case .ask(let request) = store.evaluate(credential: credential, pairing: offer, claimedName: "C")
        else { return XCTFail("Must ask") }

        now += PairingOffer.lifetime + 1
        XCTAssertThrowsError(try store.alwaysTrust(request)) { error in
            XCTAssertEqual(error as? PairingOffer.Failure, .expired)
        }
        XCTAssertTrue(store.records.isEmpty)
    }

    func testVerifiedClientIgnoresPairingOffer() throws {
        let store = makeStore()
        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: now)
        guard
            case .ask(let request) = store.evaluate(
                credential: credential,
                pairing: offer,
                verification: Self.verified(),
                claimedName: "claude"
            )
        else { return XCTFail("An untrusted signature must ask") }

        XCTAssertNil(request.pairing)
        XCTAssertNil(request.displayedPairingCode)
        let trust = try store.alwaysTrust(request)
        XCTAssertEqual(trust.record.signature, Self.claudeCode)
        XCTAssertNil(store.record(for: credential))
    }

    func testHelloCarriesPairingOffer() throws {
        let credential = PairingCredentialFile.generateCredential()
        let hello = LocalSocketHello(credential: credential, pairing: PairingOffer.make(credential: credential))
        let data = try hello.encodedWithinLimit()
        XCTAssertLessThanOrEqual(data.count - 1, LocalSocketHello.maximumLength)
        XCTAssertEqual(try LocalSocketHello.decode(data.dropLast()), hello)

        // An offer in a form this build doesn't know leaves the client unpaired instead of refusing the hello.
        let line = Data(#"{"version":1,"credential":"imcp_abc","pairing":{"nonce":1}}"#.utf8)
        let decoded = try LocalSocketHello.decode(line)
        XCTAssertNil(decoded.pairing)
        XCTAssertEqual(decoded.credential, "imcp_abc")
    }

    func testClientKeyKeepsSignedIdentifierAndSeparatesInterpreterScripts() {
        // A team-signed client keeps its identifier, whatever its arguments.
        XCTAssertEqual(
            PairingClientKey.key(identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW", commandLine: nil),
            "com.anthropic.claude-code"
        )

        let oldPython = "Python-55554944b8e7fffc7c40383381a8fe73c31fd236"
        let newPython = "Python-0123456789abcdef0123456789abcdef01234567"
        let first = PairingClientKey.key(
            identifier: oldPython,
            team: nil,
            commandLine: ["/usr/bin/python3", "-I", "/Users/me/first.py", "150"]
        )
        XCTAssertEqual(first?.hasPrefix("Python."), true)
        // An interpreter update changes the code hash but keeps the key.
        XCTAssertEqual(
            PairingClientKey.key(identifier: newPython, team: nil, commandLine: ["python3", "/Users/me/first.py"]),
            first
        )
        // Another script on the same interpreter gets its own key.
        XCTAssertNotEqual(
            PairingClientKey.key(identifier: oldPython, team: nil, commandLine: ["python3", "/Users/me/second.py"]),
            first
        )
        // The script's path isn't in the key, only its hash.
        XCTAssertFalse(first?.contains("first") ?? true)

        // Without a signing identifier, the command's name without its version stands in.
        XCTAssertEqual(
            PairingClientKey.key(identifier: nil, team: nil, commandLine: ["/opt/homebrew/bin/node22", "server.js"])?
                .hasPrefix("node."),
            true
        )
        // A client binary without a script argument is keyed by its own name.
        XCTAssertEqual(PairingClientKey.key(identifier: "myclient", team: nil, commandLine: ["./myclient"]), "myclient")

        // Fail closed: an unsigned client whose command line can't be read gets no credential.
        XCTAssertNil(PairingClientKey.key(identifier: oldPython, team: nil, commandLine: nil))
        XCTAssertNil(PairingClientKey.key(identifier: oldPython, team: nil, commandLine: []))
        XCTAssertNil(PairingClientKey.key(identifier: nil, team: nil, commandLine: ["3.12"]))
    }

    func testCommandLineOfThisProcess() {
        XCTAssertEqual(ProcessCommandLine.arguments(of: getpid()), CommandLine.arguments)
        XCTAssertNil(ProcessCommandLine.arguments(of: -1))
    }

    func testDelayedNoticeFiresOnceUnlessCancelled() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }

        // No answer from the app: the notice runs once, however often it's armed.
        let fired = Counter()
        let notice = DelayedNotice(delay: .milliseconds(20)) { fired.increment() }
        notice.arm()
        notice.arm()
        try await Task.sleep(for: .milliseconds(200))
        notice.arm()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fired.count, 1)

        // The app answers in time: nothing is printed.
        let answered = Counter()
        let quiet = DelayedNotice(delay: .milliseconds(50)) { answered.increment() }
        quiet.arm()
        quiet.cancel()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(answered.count, 0)

        // The app answered before the client's first message was relayed.
        let early = Counter()
        let never = DelayedNotice(delay: .milliseconds(10)) { early.increment() }
        never.cancel()
        never.arm()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(early.count, 0)
    }

    func testCredentialFileIsCreatedOnceAndPrivate() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-pairing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PairingCredentialFile(directory: directory)

        let first = try file.credential(forClient: "com.example.client")
        XCTAssertTrue(PairingCredentialFile.isWellFormed(first))
        XCTAssertEqual(try file.credential(forClient: "com.example.client"), first)
        XCTAssertNotEqual(try file.credential(forClient: nil), first)

        let path = directory.appendingPathComponent("com.example.client.credential").path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // A file that others can read isn't trusted, and is replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let replaced = try file.credential(forClient: "com.example.client")
        XCTAssertNotEqual(replaced, first)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        XCTAssertEqual(PairingCredentialFile.fileName(forClient: "../../etc/passwd"), "....etcpasswd.credential")
        XCTAssertEqual(PairingCredentialFile.fileName(forClient: ".."), "default.credential")
        XCTAssertEqual(PairingCredentialFile.fileName(forClient: nil), "default.credential")
    }

    func testUntrustedCredentialIsTrustedOnlyAfterApproval() throws {
        let store = makeStore()
        let credential = try store.issue(name: "Claude Desktop", trusted: false).credential

        guard case .ask(let request) = store.evaluate(credential: credential, claimedName: "Claude") else {
            return XCTFail("An untrusted credential must ask until it's approved")
        }
        XCTAssertEqual(request.record?.name, "Claude Desktop")
        XCTAssertTrue(store.trustedRecords.isEmpty)

        _ = try store.alwaysTrust(request)
        guard case .approve(let record) = store.evaluate(credential: credential, claimedName: "Claude") else {
            return XCTFail("An approved credential must approve")
        }
        XCTAssertEqual(record.name, "Claude Desktop")
        XCTAssertEqual(store.records.count, 1)
    }

    func testApprovalKeyFollowsCredentialNotName() throws {
        let store = makeStore()
        let credential = try store.issue(name: "Client", trusted: false).credential
        let first = UUID()
        let second = UUID()

        guard case .ask(let withCredential) = store.evaluate(credential: credential, claimedName: "Client"),
            case .ask(let withoutCredential) = store.evaluate(credential: nil, claimedName: "Client")
        else { return XCTFail("Both connections must ask") }

        XCTAssertEqual(
            withCredential.approvalKey(connectionID: first),
            withCredential.approvalKey(connectionID: second)
        )
        XCTAssertNotEqual(
            withoutCredential.approvalKey(connectionID: first),
            withoutCredential.approvalKey(connectionID: second)
        )
    }

    func testCooldownKeyFollowsCredentialAndIgnoresName() throws {
        let store = makeStore()
        let credential = try store.issue(name: "Client", trusted: false).credential

        guard case .ask(let withCredential) = store.evaluate(credential: credential, claimedName: "Client"),
            case .ask(let renamed) = store.evaluate(credential: credential, claimedName: "Other Name"),
            case .ask(let withoutCredential) = store.evaluate(credential: nil, claimedName: "Client"),
            case .ask(let withUnknownCredential) = store.evaluate(
                credential: ClientCredential.generate(),
                claimedName: "Client"
            )
        else { return XCTFail("Every connection must ask") }

        XCTAssertNotNil(withCredential.cooldownKey)
        XCTAssertEqual(withCredential.cooldownKey, renamed.cooldownKey)
        // A name or an unrecognized credential can be changed freely, so it keys no cooldown.
        XCTAssertNil(withoutCredential.cooldownKey)
        XCTAssertNil(withUnknownCredential.cooldownKey)
    }

    func testIdentityNoteSaysWhenClientPresentsNoCredential() throws {
        defaults.set(try JSONEncoder().encode(Set(["Claude"])), forKey: "trustedClients")
        let store = makeStore()

        guard case .ask(let unnamed) = store.evaluate(credential: nil, claimedName: "Client"),
            case .ask(let formerlyTrusted) = store.evaluate(credential: nil, claimedName: "Claude"),
            case .ask(let unknown) = store.evaluate(credential: ClientCredential.generate(), claimedName: "Client")
        else { return XCTFail("Every connection must ask") }

        XCTAssertEqual(unnamed.title, "Allow an unverified app to connect to iMCP+?")
        XCTAssertEqual(unnamed.identityNote, "iMCP+ can’t verify the app that calls itself “Client”.")
        XCTAssertNil(unnamed.legacyNameNote)
        XCTAssertEqual(formerlyTrusted.identityNote, "iMCP+ can’t verify the app that calls itself “Claude”.")
        XCTAssertEqual(formerlyTrusted.legacyNameNote, "iMCP+ no longer trusts clients by name.")
        XCTAssertEqual(unknown.identityNote, "It has a credential that iMCP+ didn’t create or has removed.")
        XCTAssertEqual(unknown.alwaysAllowLabel, "Always allow this client")
        // Fork-only: without a pairing offer, the client can only be allowed once.
        XCTAssertFalse(unknown.canAlwaysAllow)
        XCTAssertEqual(unknown.alwaysAllowNote, "This client can’t pair with iMCP+, so iMCP+ asks again next time.")
    }

    func testDialogTextForKnownCredential() throws {
        let store = makeStore()
        let credential = try store.issue(name: "Claude Desktop", trusted: false).credential
        guard case .ask(let request) = store.evaluate(credential: credential, claimedName: "Claude") else {
            return XCTFail("An untrusted credential must ask")
        }

        XCTAssertEqual(request.title, "Allow an unverified app to connect to iMCP+?")
        XCTAssertEqual(request.identityNote, "It has the credential that iMCP+ created for “Claude Desktop”.")
        XCTAssertEqual(request.alwaysAllowLabel, "Always allow this client")
        // Trusting the client trusts the credential that it already has, so there's nothing to add.
        XCTAssertNil(request.alwaysAllowNote)
        XCTAssertNil(request.sharedAccessNote)
    }

    func testServicesNote() {
        XCTAssertEqual(
            ClientCredentialStore.Request.servicesNote(for: ["Calendar", "Contacts", "Reminders"]),
            "It can use Calendar, Contacts, and Reminders."
        )
        XCTAssertEqual(ClientCredentialStore.Request.servicesNote(for: ["Calendar"]), "It can use Calendar.")
        XCTAssertEqual(ClientCredentialStore.Request.servicesNote(for: []), "No services are turned on.")
    }

    func testLegacyNameNoteForVerifiedAndUnverifiedClients() throws {
        defaults.set(try JSONEncoder().encode(Set(["claude"])), forKey: "trustedClients")
        let store = makeStore()

        guard
            case .ask(let verified) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "claude"
            ),
            case .ask(let unverified) = store.evaluate(credential: nil, claimedName: "claude")
        else { return XCTFail("Every connection must ask") }

        for request in [verified, unverified] {
            XCTAssertEqual(request.legacyNameNote, "iMCP+ no longer trusts clients by name.")
        }
        XCTAssertNil(verified.identityNote)
    }

    // MARK: - Trust by signature

    nonisolated private static let claudeCode = ClientSignature(
        identifier: "com.anthropic.claude-code",
        team: "Q6L2SF6YDW",
        publisher: "Anthropic PBC"
    )

    private static func verified(
        _ signature: ClientSignature = claudeCode,
        isApplication: Bool = false
    ) -> ClientVerification {
        .verified(VerifiedClient(signature: signature, launcherIdentifier: nil, isApplication: isApplication))
    }

    func testAlwaysTrustStoresVerifiedSignatureWithoutCredential() throws {
        let store = makeStore()
        guard
            case .ask(let request) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "claude"
            )
        else { return XCTFail("An untrusted signature must ask") }

        let trust = try store.alwaysTrust(request)
        XCTAssertEqual(trust.record.signature, Self.claudeCode)
        XCTAssertEqual(trust.record.name, "claude")
        XCTAssertEqual(trust.record.id, "signature:Q6L2SF6YDW:com.anthropic.claude-code")
        XCTAssertEqual(Array(storage.records.values), [trust.record])

        XCTAssertEqual(
            store.evaluate(credential: nil, verification: Self.verified(), claimedName: "Other"),
            .approve(trust.record)
        )
        XCTAssertEqual(store.trustedRecords, [trust.record])
        XCTAssertEqual(
            makeStore().evaluate(credential: nil, verification: Self.verified(), claimedName: "Other"),
            .approve(trust.record)
        )
    }

    func testTrustedSignatureApprovesAfterUpdate() throws {
        let store = makeStore()
        let record = try store.trust(Self.claudeCode, name: "claude")

        // An update can change the publisher's name; the identifier and the team stay.
        var updated = Self.claudeCode
        updated.publisher = "Anthropic, PBC"
        XCTAssertEqual(
            store.evaluate(credential: nil, verification: Self.verified(updated), claimedName: "x"),
            .approve(record)
        )
    }

    func testSignatureApprovesOnlyItsIdentifierAndTeam() throws {
        let store = makeStore()
        _ = try store.trust(Self.claudeCode, name: "claude")

        var otherTeam = Self.claudeCode
        otherTeam.team = "ABCDE12345"
        var otherIdentifier = Self.claudeCode
        otherIdentifier.identifier = "com.anthropic.claudefordesktop"
        for verification in [
            Self.verified(otherTeam), Self.verified(otherIdentifier), .failed(.notHardened), .unidentified,
        ] {
            guard case .ask = store.evaluate(credential: nil, verification: verification, claimedName: "claude") else {
                return XCTFail("\(verification) must ask")
            }
        }
    }

    func testUnverifiedClientKeepsCredentialFlow() throws {
        let store = makeStore()
        guard
            case .ask(let request) = store.evaluate(
                credential: nil,
                verification: .failed(.electronFuses),
                claimedName: "Code"
            )
        else { return XCTFail("A client that fails the checks must ask") }

        // The reason for the failure goes to the log; the dialog says only that the app is unverified.
        XCTAssertEqual(request.title, "Allow an unverified app to connect to iMCP+?")
        XCTAssertEqual(request.identityNote, "iMCP+ can’t verify the app that calls itself “Code”.")
        XCTAssertNil(request.verifiedClient)
        XCTAssertFalse(request.canAlwaysAllow)
        XCTAssertThrowsError(try store.alwaysTrust(request))
    }

    func testTrustedCredentialAndTrustedSignatureTogether() throws {
        let store = makeStore()
        let (credential, credentialRecord) = try store.issue(name: "Claude Desktop", trusted: true)
        let signatureRecord = try store.trust(Self.claudeCode, name: "claude")

        // The credential decides first.
        XCTAssertEqual(
            store.evaluate(credential: credential, verification: Self.verified(), claimedName: "claude"),
            .approve(credentialRecord)
        )
        // An unknown credential doesn't stop a trusted signature.
        XCTAssertEqual(
            store.evaluate(
                credential: ClientCredential.generate(),
                verification: Self.verified(),
                claimedName: "claude"
            ),
            .approve(signatureRecord)
        )
        XCTAssertEqual(Set(store.trustedRecords.map(\.id)), [credentialRecord.id, signatureRecord.id])

        try store.revoke(id: credentialRecord.id)
        XCTAssertEqual(
            store.evaluate(credential: credential, verification: Self.verified(), claimedName: "claude"),
            .approve(signatureRecord)
        )
        try store.revoke(id: signatureRecord.id)
        guard case .ask = store.evaluate(credential: credential, verification: Self.verified(), claimedName: "claude")
        else { return XCTFail("Both records are removed") }
    }

    func testVerifiedSignatureWithUntrustedSettingsCredentialTrustsSignature() throws {
        let store = makeStore()
        let credential = try store.issue(name: "Claude Desktop", trusted: false).credential
        guard
            case .ask(let request) = store.evaluate(
                credential: credential,
                verification: Self.verified(),
                claimedName: "Claude"
            )
        else { return XCTFail("An untrusted credential must ask") }

        let trust = try store.alwaysTrust(request)
        XCTAssertNotNil(trust.record.signature)
        XCTAssertFalse(store.record(for: credential)?.isTrusted ?? true)
    }

    func testRemovingSignatureReturnsItsConnectionsToClose() throws {
        // The same calls that `ServerController` makes when it approves and then removes a client.
        let store = makeStore()
        let record = try store.trust(Self.claudeCode, name: "claude")
        let credentialRecord = try store.issue(name: "Other", trusted: true).record
        var sessions = CredentialSessions()
        let connection = UUID()
        let other = UUID()
        sessions.add(connection, credentialID: record.id)
        sessions.add(other, credentialID: credentialRecord.id)

        let removal = store.remove(id: record.id, sessions: &sessions)
        XCTAssertEqual(removal.connections, [connection])
        XCTAssertNil(removal.error)
        XCTAssertEqual(sessions.connections, [credentialRecord.id: [other]])
        XCTAssertNil(store.records[record.id])
        guard case .ask = store.evaluate(credential: nil, verification: Self.verified(), claimedName: "claude") else {
            return XCTFail("A removed signature must ask")
        }
    }

    func testFailedRemovalStillReturnsConnectionsToClose() throws {
        struct Failure: Error {}
        let store = makeStore()
        let record = try store.trust(Self.claudeCode, name: "claude")
        var sessions = CredentialSessions()
        let connection = UUID()
        sessions.add(connection, credentialID: record.id)
        storage.error = Failure()

        let removal = store.remove(id: record.id, sessions: &sessions)
        XCTAssertEqual(removal.connections, [connection])
        XCTAssertNotNil(removal.error)
    }

    func testRemovingAllReturnsEveryConnectionToClose() throws {
        let store = makeStore()
        let signature = try store.trust(Self.claudeCode, name: "claude")
        let credential = try store.issue(name: "Other", trusted: true).record
        var sessions = CredentialSessions()
        let first = UUID()
        let second = UUID()
        sessions.add(first, credentialID: signature.id)
        sessions.add(second, credentialID: credential.id)

        let removal = store.removeAll(sessions: &sessions)
        XCTAssertEqual(removal.connections, [first, second])
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(sessions.connections.isEmpty)
    }

    func testSignatureKeysCoalescingAndCooldown() {
        let store = makeStore()
        guard case .ask(let first) = store.evaluate(credential: nil, verification: Self.verified(), claimedName: "a"),
            case .ask(let renamed) = store.evaluate(credential: nil, verification: Self.verified(), claimedName: "b"),
            case .ask(let failed) = store.evaluate(
                credential: nil,
                verification: .failed(.notHardened),
                claimedName: "a"
            )
        else { return XCTFail("Every connection must ask") }

        XCTAssertEqual(first.approvalKey(connectionID: UUID()), renamed.approvalKey(connectionID: UUID()))
        XCTAssertEqual(first.cooldownKey, "signature:Q6L2SF6YDW:com.anthropic.claude-code")
        XCTAssertEqual(first.cooldownKey, renamed.cooldownKey)
        XCTAssertNil(failed.cooldownKey)
    }

    func testDialogNotesForVerifiedClients() {
        let store = makeStore()
        guard
            case .ask(let tool) = store.evaluate(credential: nil, verification: Self.verified(), claimedName: "claude"),
            case .ask(let app) = store.evaluate(
                credential: nil,
                verification: Self.verified(isApplication: true),
                claimedName: "Claude"
            )
        else { return XCTFail("Every connection must ask") }

        XCTAssertEqual(tool.title, "Allow “com.anthropic.claude-code” to connect to iMCP+?")
        XCTAssertEqual(tool.verifiedPublisher, "Anthropic PBC")
        XCTAssertNil(tool.identityNote)
        XCTAssertEqual(tool.sharedAccessNote, "Other apps that run it get the same access.")
        XCTAssertEqual(tool.alwaysAllowLabel, "Always allow this app")
        XCTAssertNil(tool.alwaysAllowNote)
        XCTAssertEqual(app.sharedAccessNote, "Software that runs as you outside App Sandbox can use its connection.")

        // A certificate without an organization shows the team.
        guard
            case .ask(let teamOnly) = store.evaluate(
                credential: nil,
                verification: Self.verified(ClientSignature(identifier: "com.example.app", team: "ABCDE12345")),
                claimedName: "x"
            )
        else { return XCTFail("An untrusted signature must ask") }
        XCTAssertEqual(teamOnly.verifiedPublisher, "Team ABCDE12345")
        XCTAssertEqual(teamOnly.verifiedPublisherAccessibilityLabel, "Verified team: ABCDE12345")
        XCTAssertEqual(tool.verifiedPublisherAccessibilityLabel, "Verified publisher: Anthropic PBC")
    }

    func testSignatureRecordShowsSigningIdentifierNotReportedName() throws {
        let store = makeStore()
        guard
            case .ask(let request) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "Totally Not Claude"
            )
        else { return XCTFail("An untrusted signature must ask") }
        XCTAssertEqual(request.displayName, "com.anthropic.claude-code")

        let record = try store.alwaysTrust(request).record
        XCTAssertEqual(record.displayName, "com.anthropic.claude-code")
        // A later connection's notification names what the person approved.
        guard
            case .approve(let approved) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "Something Else"
            )
        else { return XCTFail("A trusted signature must approve") }
        XCTAssertEqual(approved.displayName, "com.anthropic.claude-code")

        // A credential keeps its stored name, and an unverified request its reported one.
        let credential = try store.issue(name: "Cursor", trusted: true).record
        XCTAssertEqual(credential.displayName, "Cursor")
        guard case .ask(let unverified) = store.evaluate(credential: nil, claimedName: "node-test") else {
            return XCTFail("An unverified client must ask")
        }
        XCTAssertEqual(unverified.displayName, "node-test")
        XCTAssertEqual(store.trustedRecords.map(\.displayName), ["com.anthropic.claude-code", "Cursor"])
    }

    func testTrustedRecordsAreInFinderOrderThenByIdentifier() throws {
        let store = makeStore()
        // Several records with the same name, so that a dictionary's order is unlikely to match by chance.
        let sameName = try (0 ..< 4).map { _ in try store.issue(name: "Client 10", trusted: true).record }
        _ = try store.issue(name: "Client 2", trusted: true)

        // A new store reads the records in the storage's order, which is a dictionary's.
        let reloaded = makeStore()
        XCTAssertEqual(
            reloaded.trustedRecords.map(\.displayName),
            ["Client 2"] + Array(repeating: "Client 10", count: 4)
        )
        XCTAssertEqual(reloaded.trustedRecords.dropFirst().map(\.id), sameName.map(\.id).sorted())
    }

    func testSignatureRecordFromEarlierBuildShowsSigningIdentifier() throws {
        // A record that this branch stored before the display name existed, with the reported name.
        let data = Data(
            #"{"id":"signature:Q6L2SF6YDW:com.anthropic.claude-code","isTrusted":true,"issuedAt":0,"name":"claude","signature":{"identifier":"com.anthropic.claude-code","publisher":"Anthropic PBC","team":"Q6L2SF6YDW"}}"#
                .utf8
        )
        let record = try JSONDecoder().decode(ClientRecord.self, from: data)
        XCTAssertEqual(record.name, "claude")
        XCTAssertEqual(record.displayName, "com.anthropic.claude-code")
    }

    func testRecordsFromEarlierVersionsDecodeWithoutSignature() throws {
        let data = Data(#"{"id":"abc","isTrusted":true,"issuedAt":0,"name":"Client"}"#.utf8)
        let record = try JSONDecoder().decode(ClientRecord.self, from: data)
        XCTAssertNil(record.signature)
        XCTAssertEqual(record.name, "Client")
    }

    func testStorageSkipsAppRecordsFromEarlierForkBuilds() {
        let app = #"{"id":"abc","isTrusted":true,"issuedAt":0,"name":"App","requirement":"anchor apple"}"#
        XCTAssertNil(KeychainClientRecordStorage.record(from: Data(app.utf8)))

        let credential = #"{"id":"abc","isTrusted":true,"issuedAt":0,"name":"Client"}"#
        XCTAssertEqual(KeychainClientRecordStorage.record(from: Data(credential.utf8))?.name, "Client")
    }

    // MARK: - Name in tool calls

    /// A tool call's confirmation or picker names a verified client by the identifier
    /// that the approval dialog showed, not by the name that the client reports.
    func testVerifiedConnectionShowsSigningIdentifierInToolCalls() throws {
        let store = makeStore()
        guard
            case .ask(let request) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "Claude"
            )
        else { return XCTFail("An untrusted signature must ask") }
        XCTAssertEqual(
            request.admission.toolCallClient(reportedName: "Messages"),
            ToolCallClient(name: "com.anthropic.claude-code", isVerified: true)
        )

        _ = try store.alwaysTrust(request)
        guard
            case .approve(let record) = store.evaluate(
                credential: nil,
                verification: Self.verified(),
                claimedName: "Messages"
            )
        else { return XCTFail("A trusted signature must approve") }
        XCTAssertEqual(
            record.admission.toolCallClient(reportedName: "Messages"),
            ToolCallClient(name: "com.anthropic.claude-code", isVerified: true)
        )
        XCTAssertEqual(
            record.admission.toolCallClient(reportedName: nil),
            ToolCallClient(name: "com.anthropic.claude-code", isVerified: true)
        )
    }

    /// A connection that a credential or the dialog for an unverified client admitted
    /// shows the name that the client reports, as before.
    func testUnverifiedConnectionShowsReportedNameInToolCalls() throws {
        let store = makeStore()
        for verification in [ClientVerification.failed(.notHardened), .unidentified] {
            guard
                case .ask(let request) = store.evaluate(
                    credential: nil,
                    verification: verification,
                    claimedName: "Claude"
                )
            else { return XCTFail("An unverified client must ask") }
            XCTAssertEqual(
                request.admission.toolCallClient(reportedName: "Claude"),
                ToolCallClient(name: "Claude", isVerified: false)
            )
            XCTAssertEqual(
                request.admission.toolCallClient(reportedName: nil),
                ToolCallClient(name: nil, isVerified: false)
            )
        }

        // A trusted credential decides before a verified signature.
        let credential = try store.issue(name: "Claude Desktop", trusted: true).credential
        guard
            case .approve(let record) = store.evaluate(
                credential: credential,
                verification: Self.verified(),
                claimedName: "Claude"
            )
        else { return XCTFail("A trusted credential must approve") }
        XCTAssertEqual(
            record.admission.toolCallClient(reportedName: "Claude"),
            ToolCallClient(name: "Claude", isVerified: false)
        )
    }

    // MARK: - Sessions

    func testRevokingCredentialReturnsItsConnections() {
        var sessions = CredentialSessions()
        let first = UUID()
        let second = UUID()
        let other = UUID()
        sessions.add(first, credentialID: "a")
        sessions.add(second, credentialID: "a")
        sessions.add(other, credentialID: "b")

        XCTAssertEqual(sessions.revoke(credentialID: "a"), [first, second])
        XCTAssertEqual(sessions.revoke(credentialID: "a"), [])
        XCTAssertEqual(sessions.connections, ["b": [other]])
    }

    func testClosedConnectionsAreForgotten() {
        var sessions = CredentialSessions()
        let closed = UUID()
        let open = UUID()
        sessions.add(closed, credentialID: "a")
        sessions.add(open, credentialID: "b")

        sessions.remove(closed)

        XCTAssertEqual(sessions.connections, ["b": [open]])
        XCTAssertEqual(sessions.revoke(credentialID: "a"), [])
    }

    func testRevokingAllReturnsEveryConnection() {
        var sessions = CredentialSessions()
        let first = UUID()
        let second = UUID()
        sessions.add(first, credentialID: "a")
        sessions.add(second, credentialID: "b")

        XCTAssertEqual(sessions.revokeAll(), [first, second])
        XCTAssertTrue(sessions.connections.isEmpty)
    }

    // MARK: - Trust by name from earlier versions

    func testNameTrustedByEarlierVersionMustReenroll() throws {
        defaults.set(try JSONEncoder().encode(Set(["Claude", "Cursor"])), forKey: "trustedClients")
        let store = makeStore()
        XCTAssertEqual(store.legacyTrustedNames, ["Claude", "Cursor"])

        let credential = PairingCredentialFile.generateCredential()
        let offer = PairingOffer.make(credential: credential, now: now)
        guard case .ask(let request) = store.evaluate(credential: credential, pairing: offer, claimedName: "Claude")
        else {
            return XCTFail("A name trusted by an earlier version must not approve")
        }
        XCTAssertTrue(request.wasTrustedByName)

        _ = try store.alwaysTrust(request)
        XCTAssertEqual(store.legacyTrustedNames, ["Cursor"])
        guard case .approve = store.evaluate(credential: credential, claimedName: "Claude") else {
            return XCTFail("The re-enrolled client's credential must approve")
        }

        store.removeLegacyTrustedName("Cursor")
        XCTAssertEqual(store.legacyTrustedNames, [])
        XCTAssertNil(defaults.object(forKey: "trustedClients"))
    }

    func testRevokeAllRemovesCredentialsAndNames() throws {
        defaults.set(try JSONEncoder().encode(Set(["Claude"])), forKey: "trustedClients")
        let store = makeStore()
        let (credential, _) = try store.issue(name: "Client", trusted: true)

        try store.revokeAll()

        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(storage.records.isEmpty)
        XCTAssertEqual(store.legacyTrustedNames, [])
        guard case .ask = store.evaluate(credential: credential, claimedName: "Client") else {
            return XCTFail("A revoked credential must ask")
        }
    }

    func testWithCallMarksClientCalls() async {
        XCTAssertFalse(ToolCallContext.isClientCall)
        await ToolCallContext.withCall(
            connectionID: UUID(),
            client: ToolCallClient(name: "Test", isVerified: false)
        ) {
            XCTAssertTrue(ToolCallContext.isClientCall)
        }
        XCTAssertFalse(ToolCallContext.isClientCall)
    }
}
