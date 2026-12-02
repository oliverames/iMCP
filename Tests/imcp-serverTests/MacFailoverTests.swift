import CryptoKit
import Foundation
import MCP
import XCTest

private let testNow = Date(timeIntervalSince1970: 1_800_000_000)
private let testKey = SymmetricKey(data: Data(repeating: 7, count: 32))
private let otherKey = SymmetricKey(data: Data(repeating: 9, count: 32))

private func message(
    method: String = "GET",
    path: String,
    headers: [String: String] = [:]
) -> HTTPRequestMessage {
    HTTPRequestMessage(method: method, path: path, headers: headers, body: Data(), keepAlive: false)
}

private func signedRequest(
    method: String = "GET",
    path: String,
    node: String = "mac-a",
    key: SymmetricKey = testKey,
    at date: Date = testNow
) -> HTTPRequestMessage {
    message(
        method: method,
        path: path,
        headers: FailoverPeerAuth.requestHeaders(method: method, path: path, node: node, key: key, now: date)
    )
}

private func makeGrant(
    id: UUID = UUID(),
    clientID: String = "client-1",
    created: TimeInterval = 100,
    rotated: TimeInterval? = nil,
    hash: UInt8 = 1,
    retired: [UInt8] = []
) -> OAuthGrant {
    OAuthGrant(
        id: id,
        clientID: clientID,
        clientName: "Claude",
        redirectHost: "claude.ai",
        resource: "https://mac.example.com/mcp",
        permissions: .readOnly,
        createdAt: Date(timeIntervalSince1970: created),
        lastUsedAt: nil,
        refreshHash: Data([hash]),
        retiredRefreshHashes: retired.map { Data([$0]) },
        rotatedAt: rotated.map { Date(timeIntervalSince1970: $0) }
    )
}

private func makeService(
    role: FailoverRole = .primary,
    key: SymmetricKey? = testKey,
    node: String = "mac-b",
    servingShared: Bool = true,
    oauth: OAuthAuthority = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
) -> FailoverPeerService {
    let service = FailoverPeerService(oauth: oauth, now: { testNow })
    service.update(.init(key: key, node: node, role: role, servingShared: servingShared))
    return service
}

/// A transport that hands each request straight to a peer service, optionally altering the answer.
private func bridge(
    _ service: FailoverPeerService,
    tamper: @escaping @Sendable (Data, [String: String]) -> (Data, [String: String]) = { ($0, $1) }
) -> FailoverPeerClient.Transport {
    { request in
        guard let url = request.url else { throw URLError(.badURL) }
        let incoming = message(
            method: request.httpMethod ?? "GET",
            path: url.path,
            headers: request.allHTTPHeaderFields ?? [:]
        )
        guard case .raw(let status, let headers, let body) = service.respond(to: incoming) else {
            throw URLError(.badServerResponse)
        }
        let (data, finalHeaders) = tamper(body, headers)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: finalHeaders
        )!
        return (data, response)
    }
}

private func makeClient(
    key: SymmetricKey = testKey,
    peerNode: String = "mac-b",
    transport: @escaping FailoverPeerClient.Transport
) -> FailoverPeerClient {
    FailoverPeerClient(
        key: key,
        ownNode: "mac-a",
        peerNode: peerNode,
        peerHost: "mac-b.imcp.dev",
        transport: transport,
        now: { testNow }
    )
}

final class FailoverPeerAuthTests: XCTestCase {
    func testSignedRequestVerifiesAndNamesTheSender() {
        let request = signedRequest(path: FailoverPeerService.statusPath)
        XCTAssertEqual(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow), "mac-a")
    }

    func testWrongKeyFails() {
        let request = signedRequest(path: FailoverPeerService.statusPath, key: otherKey)
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow))
    }

    func testFreshnessWindowIsOneHundredTwentySecondsEitherWay() {
        let request = signedRequest(path: FailoverPeerService.statusPath)
        XCTAssertNotNil(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow.addingTimeInterval(120)))
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow.addingTimeInterval(121)))
        XCTAssertNotNil(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow.addingTimeInterval(-120)))
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: request, key: testKey, now: testNow.addingTimeInterval(-121)))
    }

    func testTamperedPathMethodOrNodeFails() {
        let headers = FailoverPeerAuth.requestHeaders(
            method: "GET",
            path: FailoverPeerService.statusPath,
            node: "mac-a",
            key: testKey,
            now: testNow
        )
        let otherPath = message(path: FailoverPeerService.grantsPath, headers: headers)
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: otherPath, key: testKey, now: testNow))
        let otherMethod = message(method: "POST", path: FailoverPeerService.statusPath, headers: headers)
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: otherMethod, key: testKey, now: testNow))
        var renamed = headers
        renamed[FailoverPeerAuth.nodeHeader] = "mac-evil"
        let otherNode = message(path: FailoverPeerService.statusPath, headers: renamed)
        XCTAssertNil(FailoverPeerAuth.verifiedNode(of: otherNode, key: testKey, now: testNow))
    }

    func testMissingHeadersFail() {
        XCTAssertNil(
            FailoverPeerAuth.verifiedNode(of: message(path: FailoverPeerService.statusPath), key: testKey, now: testNow)
        )
    }

    func testResponseSignatureCoversTheBody() {
        let path = FailoverPeerService.statusPath
        let signature = FailoverPeerAuth.sign(
            FailoverPeerAuth.responseMessage(path: path, time: 5, node: "mac-b", body: Data("{}".utf8)),
            key: testKey
        )
        XCTAssertTrue(
            FailoverPeerAuth.isValid(
                signature,
                for: FailoverPeerAuth.responseMessage(path: path, time: 5, node: "mac-b", body: Data("{}".utf8)),
                key: testKey
            )
        )
        XCTAssertFalse(
            FailoverPeerAuth.isValid(
                signature,
                for: FailoverPeerAuth.responseMessage(path: path, time: 5, node: "mac-b", body: Data("{ }".utf8)),
                key: testKey
            )
        )
        XCTAssertFalse(
            FailoverPeerAuth.isValid(
                signature,
                for: FailoverPeerAuth.responseMessage(path: path, time: 6, node: "mac-b", body: Data("{}".utf8)),
                key: testKey
            )
        )
    }
}

final class FailoverPeerServiceTests: XCTestCase {
    func testRoleOffAnswers404() {
        let service = makeService(role: .off)
        XCTAssertEqual(service.respond(to: signedRequest(path: FailoverPeerService.statusPath)).statusCode, 404)
    }

    func testNoKeyAnswers404() {
        let service = makeService(key: nil)
        XCTAssertEqual(service.respond(to: signedRequest(path: FailoverPeerService.statusPath)).statusCode, 404)
    }

    func testUnsignedAnswers404() {
        let service = makeService()
        XCTAssertEqual(service.respond(to: message(path: FailoverPeerService.statusPath)).statusCode, 404)
        let wrongKey = signedRequest(path: FailoverPeerService.statusPath, key: otherKey)
        XCTAssertEqual(service.respond(to: wrongKey).statusCode, 404)
    }

    func testRequestFromItsOwnNodeAnswers404() {
        let service = makeService(node: "mac-b")
        let request = signedRequest(path: FailoverPeerService.statusPath, node: "mac-b")
        XCTAssertEqual(service.respond(to: request).statusCode, 404)
    }

    func testReplayedSignedRequestIsRefused() {
        let service = makeService()
        let request = signedRequest(path: FailoverPeerService.statusPath)
        XCTAssertEqual(service.respond(to: request).statusCode, 200)
        // The same bytes again, inside the freshness window: a replay.
        XCTAssertEqual(service.respond(to: request).statusCode, 404)
        // A new request from the same Mac has its own nonce.
        XCTAssertEqual(service.respond(to: signedRequest(path: FailoverPeerService.statusPath)).statusCode, 200)
    }

    func testRequestWithoutANonceIsRefusedNotCrashed() {
        let service = makeService()
        var headers = FailoverPeerAuth.requestHeaders(
            method: "GET",
            path: FailoverPeerService.statusPath,
            node: "mac-a",
            key: testKey,
            now: testNow
        )
        headers.removeValue(forKey: "X-iMCP-Peer-Nonce")
        let stripped = message(path: FailoverPeerService.statusPath, headers: headers)
        XCTAssertEqual(service.respond(to: stripped).statusCode, 404)
        // The old signature format, which had no nonce, doesn't pass either.
        let old = FailoverPeerAuth.sign(
            Data(
                "imcp-peer-v1\nGET\n\(FailoverPeerService.statusPath)\n\(Int(testNow.timeIntervalSince1970))\nmac-a"
                    .utf8
            ),
            key: testKey
        )
        headers["X-iMCP-Peer-Signature"] = old
        XCTAssertEqual(
            service.respond(to: message(path: FailoverPeerService.statusPath, headers: headers)).statusCode,
            404
        )
        // A swapped nonce breaks the signature, and a malformed one is refused.
        var swapped = FailoverPeerAuth.requestHeaders(
            method: "GET",
            path: FailoverPeerService.statusPath,
            node: "mac-a",
            key: testKey,
            now: testNow
        )
        swapped["X-iMCP-Peer-Nonce"] = "0123456789abcdef"
        XCTAssertEqual(
            service.respond(to: message(path: FailoverPeerService.statusPath, headers: swapped)).statusCode,
            404
        )
        swapped["X-iMCP-Peer-Nonce"] = String(repeating: "a", count: 500)
        XCTAssertEqual(
            service.respond(to: message(path: FailoverPeerService.statusPath, headers: swapped)).statusCode,
            404
        )
    }

    func testNonceCacheForgetsAfterTheWindowAndRefusesWhenFull() {
        var cache = PeerNonceCache()
        let time = Int(testNow.timeIntervalSince1970)
        XCTAssertTrue(cache.admit(nonce: "nonce-one", requestTime: time, now: testNow))
        XCTAssertFalse(cache.admit(nonce: "nonce-one", requestTime: time, now: testNow))
        // Once the request could no longer pass the freshness check, the nonce can go.
        XCTAssertTrue(cache.admit(nonce: "nonce-one", requestTime: time, now: testNow.addingTimeInterval(122)))
        var full = PeerNonceCache()
        for index in 0 ..< PeerNonceCache.maximumEntries {
            XCTAssertTrue(full.admit(nonce: "n\(index)-xxxxxxxx", requestTime: time, now: testNow))
        }
        XCTAssertFalse(full.admit(nonce: "one-too-many", requestTime: time, now: testNow))
        XCTAssertTrue(full.admit(nonce: "after-expiry", requestTime: time, now: testNow.addingTimeInterval(122)))
    }

    func testNonGetAndUnknownPathsAnswer404() {
        let service = makeService()
        XCTAssertEqual(
            service.respond(to: signedRequest(method: "POST", path: FailoverPeerService.statusPath)).statusCode,
            404
        )
        XCTAssertEqual(service.respond(to: signedRequest(path: "/.well-known/imcp-peer/other")).statusCode, 404)
    }

    func testSignedStatusRequestGetsASignedJSONStatus() throws {
        let service = makeService(role: .fallback, servingShared: false)
        let served = service.respond(to: signedRequest(path: FailoverPeerService.statusPath))
        guard case .raw(let status, let headers, let body) = served else { return XCTFail("Expected raw") }
        XCTAssertEqual(status, 200)
        XCTAssertEqual(headers["Content-Type"], "application/json")
        let decoded = try FailoverPeerClient.decoder.decode(FailoverPeerStatus.self, from: body)
        XCTAssertEqual(decoded, FailoverPeerStatus(node: "mac-b", role: "fallback", servingShared: false))
        let time = try XCTUnwrap(Int(try XCTUnwrap(headers[FailoverPeerAuth.timeHeader])))
        let signature = try XCTUnwrap(headers[FailoverPeerAuth.signatureHeader])
        XCTAssertTrue(
            FailoverPeerAuth.isValid(
                signature,
                for: FailoverPeerAuth.responseMessage(
                    path: FailoverPeerService.statusPath,
                    time: time,
                    node: "mac-b",
                    body: body
                ),
                key: testKey
            )
        )
    }

    func testGrantsPathReturnsTheOAuthSnapshot() throws {
        let storage = InMemoryOAuthGrantStorage()
        let grant = makeGrant(created: 1_799_999_000, rotated: 1_799_999_500)
        storage.grants = [grant]
        let tombstoned = UUID()
        storage.tombstones = [tombstoned: testNow.addingTimeInterval(-60)]
        let service = makeService(oauth: OAuthAuthority(storage: storage, now: { testNow }))
        let served = service.respond(to: signedRequest(path: FailoverPeerService.grantsPath))
        guard case .raw(let status, _, let body) = served else { return XCTFail("Expected raw") }
        XCTAssertEqual(status, 200)
        let snapshot = try FailoverPeerClient.decoder.decode(OAuthPeerSnapshot.self, from: body)
        XCTAssertEqual(snapshot.grants, [grant])
        XCTAssertEqual(snapshot.tombstones[tombstoned], testNow.addingTimeInterval(-60))
    }
}

final class FailoverPeerClientTests: XCTestCase {
    func testStatusRoundTripsThroughTheService() async throws {
        let service = makeService(role: .primary, servingShared: true)
        let status = try await makeClient(transport: bridge(service)).status()
        XCTAssertEqual(status, FailoverPeerStatus(node: "mac-b", role: "primary", servingShared: true))
    }

    func testGrantsRoundTripThroughTheService() async throws {
        let storage = InMemoryOAuthGrantStorage()
        let grant = makeGrant(created: 1_799_999_000)
        storage.grants = [grant]
        let service = makeService(oauth: OAuthAuthority(storage: storage, now: { testNow }))
        let snapshot = try await makeClient(transport: bridge(service)).grants()
        XCTAssertEqual(snapshot.grants, [grant])
    }

    func testAnswerLargerThanTheCapIsRefusedEvenWhenSigned() async {
        let service = makeService()
        let transport = bridge(service) { body, headers in
            // Pad the JSON with spaces and sign the result, so that only the size is wrong.
            var padded = body
            padded.append(Data(repeating: 0x20, count: 5_000_000))
            var headers = headers
            let time = Int(headers[FailoverPeerAuth.timeHeader] ?? "") ?? 0
            headers[FailoverPeerAuth.signatureHeader] = FailoverPeerAuth.sign(
                FailoverPeerAuth.responseMessage(
                    path: FailoverPeerService.statusPath,
                    time: time,
                    node: "mac-b",
                    body: padded
                ),
                key: testKey
            )
            return (padded, headers)
        }
        do {
            _ = try await makeClient(transport: transport).status()
            XCTFail("Expected tooLarge")
        } catch {
            XCTAssertEqual(error as? FailoverPeerClient.PeerError, .tooLarge)
        }
    }

    func testAnswerFromAnotherNodeThrowsWrongNode() async {
        let service = makeService(node: "mac-b")
        let client = makeClient(peerNode: "mac-c", transport: bridge(service))
        do {
            _ = try await client.status()
            XCTFail("Expected wrongNode")
        } catch {
            XCTAssertEqual(error as? FailoverPeerClient.PeerError, .wrongNode("mac-b"))
        }
    }

    func testTamperedBodyThrowsBadSignature() async {
        let service = makeService()
        let transport = bridge(service) { _, headers in
            (Data(#"{"node":"mac-b","role":"primary","servingShared":false,"version":1}"#.utf8), headers)
        }
        do {
            _ = try await makeClient(transport: transport).status()
            XCTFail("Expected badSignature")
        } catch {
            XCTAssertEqual(error as? FailoverPeerClient.PeerError, .badSignature)
        }
    }

    func testMissingSignatureThrowsBadSignature() async {
        let service = makeService()
        let transport = bridge(service) { body, headers in
            var headers = headers
            headers.removeValue(forKey: FailoverPeerAuth.signatureHeader)
            return (body, headers)
        }
        do {
            _ = try await makeClient(transport: transport).status()
            XCTFail("Expected badSignature")
        } catch {
            XCTAssertEqual(error as? FailoverPeerClient.PeerError, .badSignature)
        }
    }

    func testPeerRefusingTheRequestThrowsBadStatus() async {
        // The service holds a different key, so it answers 404 to the client's signature.
        let service = makeService(key: otherKey)
        do {
            _ = try await makeClient(transport: bridge(service)).status()
            XCTFail("Expected badStatus")
        } catch {
            XCTAssertEqual(error as? FailoverPeerClient.PeerError, .badStatus(404))
        }
    }
}

final class FailoverPolicyTests: XCTestCase {
    private let up = FailoverPeerStatus(node: "mac-a", role: "primary", servingShared: true)
    private let upNotServing = FailoverPeerStatus(node: "mac-a", role: "primary", servingShared: false)

    func testClaimsOnlyOnTheThirdFailureInARow() {
        var policy = FailoverPolicy()
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .claim)
        // It keeps asserting while the primary stays away.
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: true), .claim)
    }

    func testASuccessResetsTheFailureCount() {
        var policy = FailoverPolicy()
        _ = policy.fallbackStep(peer: nil, isServingShared: false)
        _ = policy.fallbackStep(peer: nil, isServingShared: false)
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: false), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: false), .claim)
    }

    func testReleasesOnlyAfterTwoSuccessesWhilePeerReportsServingShared() {
        var policy = FailoverPolicy()
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: true), .none)
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: true), .release)
    }

    func testDoesNotReleaseWhilePeerIsNotServingSharedOrThisMacIsNot() {
        var policy = FailoverPolicy()
        for _ in 0 ..< 4 {
            XCTAssertEqual(policy.fallbackStep(peer: upNotServing, isServingShared: true), .none)
        }
        var idle = FailoverPolicy()
        for _ in 0 ..< 4 {
            XCTAssertEqual(idle.fallbackStep(peer: up, isServingShared: false), .none)
        }
    }

    func testAFailureResetsTheSuccessCountBeforeRelease() {
        var policy = FailoverPolicy()
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: true), .none)
        XCTAssertEqual(policy.fallbackStep(peer: nil, isServingShared: true), .none)
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: true), .none)
        XCTAssertEqual(policy.fallbackStep(peer: up, isServingShared: true), .release)
    }
}

@MainActor
final class FailoverControllerHelperTests: XCTestCase {
    func testHostJoinsNodeAndDomain() {
        XCTAssertEqual(FailoverController.host(node: "mac-a", domain: "imcp.dev"), "mac-a.imcp.dev")
        XCTAssertEqual(
            FailoverController.host(node: "Oliver's MacBook Pro", domain: "IMCP.dev"),
            "olivers-macbook-pro.imcp.dev"
        )
        XCTAssertNil(FailoverController.host(node: "", domain: "imcp.dev"))
        XCTAssertNil(FailoverController.host(node: "mac-a", domain: ""))
    }

    func testSharedPolicyByRoleAndState() {
        typealias C = FailoverController
        XCTAssertEqual(C.sharedPolicy(role: .off, active: false, servingShared: false), .exclusive)
        XCTAssertEqual(C.sharedPolicy(role: .primary, active: true, servingShared: true), .claim)
        XCTAssertEqual(C.sharedPolicy(role: .fallback, active: true, servingShared: false), .serveOnly)
        XCTAssertEqual(C.sharedPolicy(role: .fallback, active: true, servingShared: true), .claim)
        // Not ready (no key or no peer): the primary still serves the address, the fallback stands by.
        XCTAssertEqual(C.sharedPolicy(role: .primary, active: false, servingShared: true), .claim)
        XCTAssertEqual(C.sharedPolicy(role: .primary, active: false, servingShared: false), .claim)
        XCTAssertEqual(C.sharedPolicy(role: .fallback, active: false, servingShared: true), .serveOnly)
        XCTAssertEqual(C.sharedPolicy(role: .off, active: false, servingShared: true), .exclusive)
    }
}

final class OAuthPeerMergeTests: XCTestCase {
    private let host = "mac-imcp.example.ts.net"
    private var resource: String { "https://\(host)/mcp" }
    private let redirect = "https://claude.ai/api/mcp/auth_callback"
    private let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    private let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = testNow
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private func makeAuthority(
        storage: InMemoryOAuthGrantStorage = InMemoryOAuthGrantStorage(),
        clock: Clock
    ) -> OAuthAuthority {
        OAuthAuthority(storage: storage, fetchMetadata: { _ in throw URLError(.cannotFindHost) }, now: { clock.now })
    }

    /// Registers an app, approves it, and exchanges the code, as one Mac would.
    private func connect(_ authority: OAuthAuthority, client existing: OAuthClient? = nil) throws -> (
        OAuthClient, OAuthTokens
    ) {
        let client = try existing ?? authority.register(name: "Claude", redirectURIs: [redirect])
        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: redirect,
                state: "s",
                challenge: challenge,
                resource: resource
            )
        )
        let secret = authority.takePollSecret(forPending: request.id)
        authority.setDecision(.approved(readOnly: true), for: request.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            throw XCTSkip("Not approved")
        }
        let tokens = try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: redirect,
            verifier: verifier,
            resource: nil,
            host: host
        )
        return (client, tokens)
    }

    // MARK: Screening a peer's grants

    private func peerGrant(
        resource: String,
        name: String = "Claude",
        id: UUID = UUID()
    ) -> OAuthGrant {
        var grant = makeGrant(id: id)
        grant.resource = resource
        grant.clientName = name
        return grant
    }

    func testPeerGrantsForAnotherResourceAreDropped() throws {
        let clock = Clock()
        let macB = makeAuthority(clock: clock)
        let ours = peerGrant(resource: resource)
        let snapshot = OAuthPeerSnapshot(
            grants: [ours, peerGrant(resource: "https://evil.example/mcp"), peerGrant(resource: "https://other/mcp")],
            tombstones: [:]
        )
        XCTAssertTrue(try macB.mergePeerSnapshot(snapshot, publicResources: [resource]))
        XCTAssertEqual(macB.peerSnapshot().grants.map(\.id), [ours.id])
        // With no public address of its own, this Mac takes none.
        let macC = makeAuthority(clock: clock)
        XCTAssertFalse(try macC.mergePeerSnapshot(snapshot, publicResources: []))
        XCTAssertTrue(macC.peerSnapshot().grants.isEmpty)
    }

    func testPeerGrantNamesAreCleanedLikeRegisteredOnes() throws {
        let macB = makeAuthority(clock: Clock())
        let spoof = "Approve\u{202E}\n\tiMCP Admin " + String(repeating: "x", count: 200)
        let snapshot = OAuthPeerSnapshot(grants: [peerGrant(resource: resource, name: spoof)], tombstones: [:])
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        let name = try XCTUnwrap(macB.peerSnapshot().grants.first?.clientName)
        XCTAssertEqual(name, ClientName.sanitized(spoof))
        XCTAssertLessThanOrEqual(name.count, ClientName.maximumLength)
        XCTAssertFalse(name.contains("\n"))
        XCTAssertFalse(name.unicodeScalars.contains("\u{202E}"))
    }

    func testOnlyTheFirstPeerGrantsUpToTheCapAreRead() throws {
        let macB = makeAuthority(clock: Clock())
        let grants = (0 ..< OAuthAuthority.maximumPeerGrants + 25).map { _ in peerGrant(resource: resource) }
        try macB.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: grants, tombstones: [:]),
            publicResources: [resource]
        )
        XCTAssertEqual(macB.peerSnapshot().grants.map(\.id), grants.prefix(OAuthAuthority.maximumPeerGrants).map(\.id))
    }

    // MARK: Pure merge rule

    func testPeerGrantThisMacLacksIsAdded() {
        let theirs = makeGrant()
        let merged = OAuthAuthority.mergeGrants(local: [], peer: [theirs], tombstones: [:])
        XCTAssertEqual(merged.grants, [theirs])
        XCTAssertTrue(merged.forked.isEmpty)
    }

    func testSharedGrantTakesTheCopyFurtherAlongTheChain() {
        let id = UUID()
        let behind = makeGrant(id: id, rotated: 200, hash: 1)
        let ahead = makeGrant(id: id, rotated: 300, hash: 2, retired: [1])
        for (local, peer) in [(behind, ahead), (ahead, behind)] {
            let merged = OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: [:])
            XCTAssertEqual(merged.grants.map(\.refreshHash), [Data([2])])
            XCTAssertEqual(merged.grants.first?.retiredRefreshHashes, [Data([1])])
            XCTAssertTrue(merged.forked.isEmpty)
        }
    }

    func testTheNewerAccessChoiceWinsOnEitherMac() {
        let id = UUID()
        var readOnly = makeGrant(id: id, rotated: 200, hash: 1)
        readOnly.permissions = .readOnly
        var widened = readOnly
        widened.permissions = .allTools
        widened.scope = "mcp mcp:write"
        widened.accessChangedAt = Date(timeIntervalSince1970: 500)
        // The same token on both Macs, and further along the chain on the one that didn't change access.
        var ahead = makeGrant(id: id, rotated: 300, hash: 2, retired: [1])
        ahead.permissions = .readOnly
        for (local, peer) in [(readOnly, widened), (widened, readOnly), (ahead, widened), (widened, ahead)] {
            let merged = OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: [:])
            XCTAssertEqual(merged.grants.first?.permissions, .allTools)
            XCTAssertEqual(merged.grants.first?.accessChangedAt, widened.accessChangedAt)
        }
    }

    func testGrantThatRotatedOnBothMacsIsForked() {
        // Both Macs rotated from token 1: one of them took a token the other had replaced.
        let id = UUID()
        let ours = makeGrant(id: id, rotated: 200, hash: 2, retired: [1])
        let theirs = makeGrant(id: id, rotated: 300, hash: 3, retired: [1])
        let merged = OAuthAuthority.mergeGrants(local: [ours], peer: [theirs], tombstones: [:])
        XCTAssertTrue(merged.grants.isEmpty)
        XCTAssertEqual(merged.forked, [id])
    }

    func testChainsTooFarApartToCompareAreForked() {
        let id = UUID()
        let behind = makeGrant(id: id, hash: 1)
        let ahead = makeGrant(id: id, hash: 9, retired: [4, 5, 6, 7, 8])
        let merged = OAuthAuthority.mergeGrants(local: [behind], peer: [ahead], tombstones: [:])
        XCTAssertTrue(merged.grants.isEmpty)
        XCTAssertEqual(merged.forked, [id])
    }

    func testFailedSaveDuringAMergeStillEndsTheGrant() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let storageB = InMemoryOAuthGrantStorage()
        let macB = makeAuthority(storage: storageB, clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        try macA.revoke(id: try XCTUnwrap(macA.allGrants.first).id)
        storageB.failsToSave = true
        XCTAssertThrowsError(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testTombstoneOnEitherSideRemovesTheGrant() {
        let local = makeGrant()
        let peer = makeGrant()
        let tombstones = [local.id: testNow, peer.id: testNow]
        XCTAssertTrue(
            OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: tombstones).grants.isEmpty
        )
    }

    func testSameIDForAnotherClientIsNotAdopted() {
        let id = UUID()
        let ours = makeGrant(id: id, clientID: "a", rotated: 200, hash: 1)
        let theirs = makeGrant(id: id, clientID: "b", rotated: 900, hash: 2)
        XCTAssertEqual(OAuthAuthority.mergeGrants(local: [ours], peer: [theirs], tombstones: [:]).grants, [ours])
    }

    // MARK: Tombstones

    func testRevokeRecordsATombstoneInThePeerSnapshot() throws {
        let clock = Clock()
        let storage = InMemoryOAuthGrantStorage()
        let authority = makeAuthority(storage: storage, clock: clock)
        _ = try connect(authority)
        let id = try XCTUnwrap(authority.allGrants.first).id
        XCTAssertTrue(authority.peerSnapshot().tombstones.isEmpty)

        clock.advance(10)
        try authority.revoke(id: id)
        let snapshot = authority.peerSnapshot()
        XCTAssertEqual(snapshot.tombstones[id], clock.now)
        XCTAssertTrue(snapshot.grants.isEmpty)
        XCTAssertEqual(storage.tombstones[id], clock.now)
    }

    func testReconnectingAppTombstonesItsEarlierGrant() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let (client, _) = try connect(authority)
        let first = try XCTUnwrap(authority.allGrants.first).id
        clock.advance(10)
        _ = try connect(authority, client: client)

        let snapshot = authority.peerSnapshot()
        XCTAssertEqual(snapshot.grants.count, 1)
        XCTAssertNotEqual(snapshot.grants.first?.id, first)
        XCTAssertEqual(snapshot.tombstones[first], clock.now)
    }

    func testTombstonesDoNotExpire() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        _ = try connect(authority)
        let id = try XCTUnwrap(authority.allGrants.first).id
        try authority.revoke(id: id)
        clock.advance(60 * 60 * 24 * 400)
        XCTAssertNotNil(authority.peerSnapshot().tombstones[id])
    }

    func testRevocationThatFailedToSaveStillReachesThePeer() throws {
        let clock = Clock()
        let storageA = InMemoryOAuthGrantStorage()
        let macA = makeAuthority(storage: storageA, clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        let id = try XCTUnwrap(macA.allGrants.first).id

        storageA.failsToSave = true
        XCTAssertThrowsError(try macA.revoke(id: id))
        XCTAssertNotNil(macA.peerSnapshot().tombstones[id])
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testMergeRefusesWhenTombstonesAreUnreadable() throws {
        final class UnreadableTombstones: OAuthGrantStorage {
            func load() throws -> [OAuthGrant] { [] }
            func save(_ grants: [OAuthGrant]) throws {}
            func loadTombstones() throws -> [UUID: Date] { throw URLError(.cannotDecodeContentData) }
            func saveTombstones(_ tombstones: [UUID: Date]) throws {}
        }
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        _ = try connect(macA)
        let macB = OAuthAuthority(
            storage: UnreadableTombstones(),
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now }
        )
        XCTAssertThrowsError(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertTrue(macB.allGrants.isEmpty)
    }

    func testReusedTokenOnTheOtherMacEndsTheGrantOnBoth() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, first) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        // The client rotates on A; someone holding the old token uses it on B before the Macs sync.
        clock.advance(10)
        _ = try macA.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        _ = try macB.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)

        clock.advance(10)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
        try macA.mergePeerSnapshot(macB.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macA.allGrants.isEmpty)
    }

    // MARK: Between two Macs

    func testGrantApprovedOnOneMacWorksOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)

        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        // Merging the same snapshot again changes nothing.
        XCTAssertFalse(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        let onB = try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        XCTAssertNotNil(macB.authenticate(accessToken: onB.accessToken, resource: resource))
    }

    func testRefreshOnOneMacLetsTheOtherAcceptTheRotatedToken() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, first) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        clock.advance(60)
        let rotated = try macA.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        XCTAssertEqual(macA.allGrants.first?.rotatedAt, clock.now)

        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        let onB = try macB.refresh(
            refreshToken: rotated.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host
        )
        XCTAssertNotNil(macB.authenticate(accessToken: onB.accessToken, resource: resource))
    }

    func testRevokeOnOneMacEndsTheGrantOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(macB.allGrants.count, 1)

        clock.advance(5)
        try macA.revoke(id: try XCTUnwrap(macA.allGrants.first).id)
        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertTrue(macB.allGrants.isEmpty)
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        // The revoked grant doesn't come back when B's snapshot returns to A, or A's again to B.
        try macA.mergePeerSnapshot(macB.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macA.allGrants.isEmpty)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
    }

    func testReconnectOnOneMacReplacesTheGrantOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, _) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        let old = try XCTUnwrap(macB.allGrants.first).id

        clock.advance(30)
        _ = try connect(macA, client: client)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(macB.allGrants.count, 1)
        XCTAssertNotEqual(macB.allGrants.first?.id, old)
    }
}

final class PublicSiteTests: XCTestCase {
    /// The test bundle doesn't hold the app icons, which belong to the app bundle.
    private var bundleWithoutIcons: Bundle { Bundle(for: PublicSiteTests.self) }

    private func body(_ served: ServedResponse?) -> (status: Int, headers: [String: String], body: Data)? {
        guard case .raw(let status, let headers, let body)? = served else { return nil }
        return (status, headers, body)
    }

    func testHomePageIsHTMLThatLinksTheFavicon() throws {
        let served = try XCTUnwrap(
            body(PublicSite.response(for: message(path: "/"), bundle: bundleWithoutIcons))
        )
        XCTAssertEqual(served.status, 200)
        XCTAssertTrue(try XCTUnwrap(served.headers["Content-Type"]).hasPrefix("text/html"))
        let html = String(decoding: served.body, as: UTF8.self)
        XCTAssertTrue(html.contains(#"href="/favicon.ico""#))
    }

    func testHeadReturnsHeadersWithoutABody() throws {
        let served = try XCTUnwrap(
            body(PublicSite.response(for: message(method: "HEAD", path: "/"), bundle: bundleWithoutIcons))
        )
        XCTAssertEqual(served.status, 200)
        XCTAssertTrue(served.body.isEmpty)
    }

    func testOtherMethodsGet405() throws {
        for path in ["/", "/favicon.ico"] {
            let served = try XCTUnwrap(
                body(PublicSite.response(for: message(method: "POST", path: path), bundle: bundleWithoutIcons))
            )
            XCTAssertEqual(served.status, 405, path)
            XCTAssertEqual(served.headers["Allow"], "GET, HEAD")
        }
    }

    func testIconPathsAnswer404WhenTheBundleLacksTheFile() throws {
        XCTAssertNil(bundleWithoutIcons.url(forResource: "imcp-favicon", withExtension: "ico"))
        for path in PublicSite.iconFiles.keys {
            let served = try XCTUnwrap(
                body(PublicSite.response(for: message(path: path), bundle: bundleWithoutIcons)),
                path
            )
            XCTAssertEqual(served.status, 404, path)
        }
    }

    /// A bundle that holds the app's real public icon files, as the app bundle does.
    private func bundleWithIcons() throws -> Bundle {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "App/PublicIcons", directoryHint: .isDirectory)
        let root = FileManager.default.temporaryDirectory.appending(path: "PublicSiteTests-\(UUID().uuidString).bundle")
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
            try FileManager.default.copyItem(at: source.appending(path: name), to: resources.appending(path: name))
        }
        return try XCTUnwrap(Bundle(url: root))
    }

    func testIconFilesAreServedWithTheirContentType() throws {
        let bundle = try bundleWithIcons()
        let pngSignature = Data([0x89, 0x50, 0x4E, 0x47])
        let icoSignature = Data([0x00, 0x00, 0x01, 0x00])
        for (path, file) in PublicSite.iconFiles {
            let served = try XCTUnwrap(body(PublicSite.response(for: message(path: path), bundle: bundle)), path)
            XCTAssertEqual(served.status, 200, path)
            XCTAssertEqual(served.headers["Content-Type"], file.contentType, path)
            XCTAssertEqual(served.body.prefix(4), file.ext == "ico" ? icoSignature : pngSignature, path)
        }
    }

    func testTheIconsAreTheSizesThatTheServerInfoNames() throws {
        let bundle = try bundleWithIcons()
        for icon in ServerIdentity.iconPaths {
            let served = try XCTUnwrap(body(PublicSite.response(for: message(path: icon.path), bundle: bundle)))
            // A PNG's width and height are the two big-endian integers after the "IHDR" tag.
            let width = served.body[16 ..< 20].reduce(0) { $0 << 8 | Int($1) }
            let height = served.body[20 ..< 24].reduce(0) { $0 << 8 | Int($1) }
            XCTAssertEqual([width, height], [icon.size, icon.size], icon.path)
        }
    }

    func testOtherPathsAreNotHandled() {
        XCTAssertFalse(PublicSite.handles(path: "/mcp"))
        XCTAssertNil(PublicSite.response(for: message(path: "/mcp"), bundle: bundleWithoutIcons))
    }
}

// MARK: - Setup

final class FailoverRecoveryKeyTests: XCTestCase {
    func testNewKeysRoundTripAsSevenGroupsOfFour() throws {
        for _ in 0 ..< 50 {
            let key = FailoverRecoveryKey.generate()
            let text = try XCTUnwrap(FailoverRecoveryKey.encode(key))
            XCTAssertEqual(text.count, 34)
            XCTAssertEqual(text.split(separator: "-").map(\.count), [4, 4, 4, 4, 4, 4, 4])
            let decoded = try XCTUnwrap(FailoverRecoveryKey.decode(text))
            XCTAssertEqual(decoded.withUnsafeBytes { Data($0) }, key.withUnsafeBytes { Data($0) })
            XCTAssertEqual(FailoverRecoveryKey.read(text), .valid)
        }
    }

    func testReadingForgivesCaseSpacesAndLookAlikes() throws {
        let key = SymmetricKey(data: Data(0 ..< 16))
        let text = try XCTUnwrap(FailoverRecoveryKey.encode(key))
        let typed = text.lowercased().replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: "0", with: "o")
        let decoded = try XCTUnwrap(FailoverRecoveryKey.decode(typed))
        XCTAssertEqual(decoded.withUnsafeBytes { Data($0) }, Data(0 ..< 16))
    }

    func testAMistypedCharacterFailsTheCheck() throws {
        let text = try XCTUnwrap(FailoverRecoveryKey.encode(SymmetricKey(data: Data(0 ..< 16))))
        var characters = Array(text)
        characters[5] = characters[5] == "A" ? "B" : "A"
        let mistyped = String(characters)
        XCTAssertNil(FailoverRecoveryKey.decode(mistyped))
        XCTAssertEqual(FailoverRecoveryKey.read(mistyped), .invalid)
    }

    func testPartialForeignAndOverlongInput() {
        XCTAssertEqual(FailoverRecoveryKey.read(""), .incomplete(typed: 0))
        XCTAssertEqual(FailoverRecoveryKey.read("ABCD-EF"), .incomplete(typed: 6))
        XCTAssertEqual(FailoverRecoveryKey.read("ABCU"), .invalid)
        XCTAssertEqual(FailoverRecoveryKey.read(String(repeating: "A", count: 29)), .invalid)
        XCTAssertNil(FailoverRecoveryKey.decode("ABCD"))
    }

    func testOnlySixteenByteKeysHaveATypedForm() {
        XCTAssertNil(FailoverRecoveryKey.encode(testKey))
        XCTAssertNotNil(FailoverRecoveryKey.encode(SymmetricKey(size: .bits128)))
    }
}

final class FailoverSetupDraftTests: XCTestCase {
    private func draft(
        role: FailoverRole = .primary,
        own: String = "macbook-pro",
        peer: String = "home-server",
        domain: String = "imcp.dev",
        key: FailoverSetupDraft.KeySource = .create
    ) -> FailoverSetupDraft {
        FailoverSetupDraft(role: role, ownNode: own, peerNode: peer, domain: domain, keySource: key)
    }

    func testInitialChoicesFollowTheRoleAndTheKey() {
        let fresh = FailoverSetupDraft.initial(
            role: .off,
            ownNode: "macbook-pro",
            peerNode: "",
            nodeDomain: "",
            sharedHostname: "imcp.dev",
            zoneNames: [],
            hasKey: false
        )
        XCTAssertEqual(fresh.role, .primary)
        XCTAssertEqual(fresh.keySource, .create)
        XCTAssertEqual(fresh.domain, "imcp.dev")

        let fallback = FailoverSetupDraft.initial(
            role: .fallback,
            ownNode: "home-server",
            peerNode: "macbook-pro",
            nodeDomain: "nodes.example.com",
            sharedHostname: "imcp.dev",
            zoneNames: [],
            hasKey: false
        )
        XCTAssertEqual(fallback.keySource, .enter)
        XCTAssertEqual(fallback.domain, "nodes.example.com")

        let configured = FailoverSetupDraft.initial(
            role: .fallback,
            ownNode: "home-server",
            peerNode: "macbook-pro",
            nodeDomain: "imcp.dev",
            sharedHostname: "imcp.dev",
            zoneNames: [],
            hasKey: true
        )
        XCTAssertEqual(configured.keySource, .keepCurrent)
    }

    func testDefaultDomainIsTheZoneThatHoldsTheSharedHostname() {
        XCTAssertEqual(FailoverSetupDraft.defaultDomain(sharedHostname: "imcp.dev", zoneNames: []), "imcp.dev")
        XCTAssertEqual(
            FailoverSetupDraft.defaultDomain(sharedHostname: "MCP.Example.com.", zoneNames: ["example.com"]),
            "example.com"
        )
        XCTAssertEqual(
            FailoverSetupDraft.defaultDomain(
                sharedHostname: "mcp.lab.example.com",
                zoneNames: ["example.com", "lab.example.com"]
            ),
            "lab.example.com"
        )
        XCTAssertEqual(
            FailoverSetupDraft.defaultDomain(sharedHostname: "mcp.example.com", zoneNames: []),
            "example.com"
        )
        XCTAssertEqual(FailoverSetupDraft.defaultDomain(sharedHostname: "", zoneNames: ["imcp.dev"]), "")
    }

    func testRoleChangesMoveTheKeyStepUnlessAKeyIsKept() {
        var choice = draft(key: .create)
        choice.setRole(.fallback)
        XCTAssertEqual(choice.keySource, .enter)
        choice.setRole(.primary)
        XCTAssertEqual(choice.keySource, .create)
        choice.setRole(.off)
        XCTAssertEqual(choice.role, .primary)

        var kept = draft(key: .keepCurrent)
        kept.setRole(.fallback)
        XCTAssertEqual(kept.role, .fallback)
        XCTAssertEqual(kept.keySource, .keepCurrent)
    }

    func testNamesAreCleanedIntoAddresses() {
        let choice = draft(own: "MacBook Pro", peer: "Home Server", domain: "IMCP.dev.")
        XCTAssertEqual(choice.nameProblems(sharedHostname: "imcp.dev"), [])
        XCTAssertEqual(choice.ownAddress, "macbook-pro.imcp.dev")
        XCTAssertEqual(choice.peerAddress, "home-server.imcp.dev")
    }

    func testNameProblems() {
        XCTAssertEqual(draft(peer: "").nameProblems(sharedHostname: "imcp.dev"), [.peerName])
        XCTAssertEqual(draft(own: "—").nameProblems(sharedHostname: "imcp.dev"), [.ownName])
        XCTAssertEqual(draft(peer: "MacBook Pro").nameProblems(sharedHostname: "imcp.dev"), [.sameNames])
        XCTAssertEqual(draft(domain: "imcp").nameProblems(sharedHostname: "imcp.dev"), [.domain])
        XCTAssertEqual(draft(domain: "imcp..dev").nameProblems(sharedHostname: "imcp.dev"), [.domain])
        XCTAssertEqual(draft(domain: "im cp.dev").nameProblems(sharedHostname: "imcp.dev"), [.domain])
        XCTAssertEqual(draft(own: "imcp", domain: "dev.").nameProblems(sharedHostname: "imcp.dev"), [.domain])
        XCTAssertEqual(
            draft(own: "mcp", domain: "example.com").nameProblems(sharedHostname: "mcp.example.com"),
            [.ownAddressIsShared]
        )
        XCTAssertEqual(
            draft(peer: "mcp", domain: "example.com").nameProblems(sharedHostname: "mcp.example.com"),
            [.peerAddressIsShared]
        )
        XCTAssertEqual(draft(role: .off).nameProblems(sharedHostname: ""), [.noRole])
    }

    func testKeyProblems() throws {
        XCTAssertNil(draft(key: .create).keyProblem(hasCurrentKey: false))
        XCTAssertNil(draft(key: .keepCurrent).keyProblem(hasCurrentKey: true))
        XCTAssertEqual(draft(key: .keepCurrent).keyProblem(hasCurrentKey: false), .noCurrentKey)

        var entering = draft(key: .enter)
        XCTAssertEqual(entering.keyProblem(hasCurrentKey: true), .keyIncomplete)
        entering.enteredKey = "ABCU"
        XCTAssertEqual(entering.keyProblem(hasCurrentKey: true), .keyInvalid)
        entering.enteredKey = try XCTUnwrap(FailoverRecoveryKey.encode(FailoverRecoveryKey.generate()))
        XCTAssertNil(entering.keyProblem(hasCurrentKey: false))
    }
}

@MainActor
final class FailoverControllerSetupTests: XCTestCase {
    func testApplySetupStoresNamesAndRoleTogether() throws {
        let suite = "FailoverControllerSetupTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tunnel = CloudflareTunnelController(
            secretStorage: InMemoryCloudflareSecretStorage(),
            defaults: defaults,
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: "Test Mac"
        )
        let failover = FailoverController(tunnel: tunnel, defaults: defaults, computerName: "Test Mac")
        XCTAssertEqual(failover.role, .off)

        try failover.applySetup(
            role: .fallback,
            ownNode: "home-server",
            peerNode: "macbook-pro",
            nodeDomain: "imcp.dev",
            newKey: nil
        )
        XCTAssertEqual(failover.role, .fallback)
        XCTAssertEqual(defaults.string(forKey: "failoverRole"), "fallback")
        XCTAssertEqual(defaults.string(forKey: "failoverOwnNode"), "home-server")
        XCTAssertEqual(defaults.string(forKey: "failoverPeerNode"), "macbook-pro")
        XCTAssertEqual(defaults.string(forKey: "failoverNodeDomain"), "imcp.dev")
        XCTAssertEqual(failover.peerHost, "macbook-pro.imcp.dev")
        XCTAssertEqual(tunnel.nodeHostname, "home-server.imcp.dev")
        XCTAssertEqual(tunnel.sharedPolicy, .serveOnly)
        XCTAssertFalse(failover.isServingShared)
        // No key on this test Mac, so failover can't run its checks yet.
        XCTAssertFalse(failover.isReady)
        XCTAssertNil(failover.currentRecoveryKey)

        try failover.applySetup(
            role: .primary,
            ownNode: "home-server",
            peerNode: "macbook-pro",
            nodeDomain: "imcp.dev",
            newKey: nil
        )
        XCTAssertTrue(failover.isServingShared)
        XCTAssertEqual(tunnel.sharedPolicy, .claim)
    }
}

final class ServerIdentityTests: XCTestCase {
    private func serverInfo(_ data: Data) throws -> [String: Any] {
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(message["result"] as? [String: Any])
        return try XCTUnwrap(result["serverInfo"] as? [String: Any])
    }

    func testOriginAcceptsOnlyPlainHostNames() {
        XCTAssertEqual(ServerIdentity.origin(forHost: "Mac-A.imcp.dev"), "https://mac-a.imcp.dev")
        for host in [nil, "", "evil.com/x", "a b", "host:443", "user@host", "?x"] as [String?] {
            XCTAssertNil(ServerIdentity.origin(forHost: host), host ?? "nil")
        }
    }

    func testInitializeResultGetsTitleWebsiteAndIconsOnTheRequestedHost() throws {
        let result = Data(
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"iMCP","version":"1.0"}}}"#
                .utf8
        )
        let info = try serverInfo(ServerIdentity.decorate(result, origin: "https://mac-a.imcp.dev"))
        XCTAssertEqual(info["name"] as? String, "iMCP")
        XCTAssertEqual(info["title"] as? String, "iMCP")
        XCTAssertEqual(info["websiteUrl"] as? String, "https://mac-a.imcp.dev")
        let icons = try XCTUnwrap(info["icons"] as? [[String: Any]])
        XCTAssertEqual(
            icons.compactMap { $0["src"] as? String },
            ["https://mac-a.imcp.dev/icon-512.png", "https://mac-a.imcp.dev/icon-192.png"]
        )
        XCTAssertEqual(icons.compactMap { $0["mimeType"] as? String }, ["image/png", "image/png"])
        XCTAssertEqual(icons.compactMap { ($0["sizes"] as? [String])?.first }, ["512x512", "192x192"])
    }

    func testWithoutAHostOnlyTheTitleIsAdded() throws {
        let result = Data(#"{"id":1,"result":{"serverInfo":{"name":"iMCP","version":"1"}}}"#.utf8)
        let info = try serverInfo(ServerIdentity.decorate(result, origin: nil))
        XCTAssertEqual(info["title"] as? String, "iMCP")
        XCTAssertNil(info["icons"])
        XCTAssertNil(info["websiteUrl"])
    }

    func testOtherMessagesPassThroughUnchanged() {
        let messages = [
            #"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#,
            #"{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"serverInfo"}]}}"#,
        ].map { Data($0.utf8) }
        for message in messages {
            XCTAssertEqual(ServerIdentity.decorate(message, origin: "https://imcp.dev"), message)
        }
    }

    func testAClientSeesTheIdentityInTheInitializeResult() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = MCP.Server(name: "iMCP", version: "1")
        try await server.start(transport: IdentityTransport(serverTransport, origin: "https://imcp.dev"))
        let client = MCP.Client(name: "test", version: "1")
        let result = try await client.connect(transport: clientTransport)

        XCTAssertEqual(result.serverInfo.title, "iMCP")
        XCTAssertEqual(result.serverInfo.websiteUrl, "https://imcp.dev")
        XCTAssertEqual(result.serverInfo.icons?.first?.src, "https://imcp.dev/icon-512.png")
        XCTAssertEqual(result.serverInfo.icons?.first?.mimeType, "image/png")
        XCTAssertEqual(result.serverInfo.icons?.first?.sizes, ["512x512"])
        await client.disconnect()
        await server.stop()
    }
}
