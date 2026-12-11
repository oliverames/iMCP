import CryptoKit
import Foundation
import XCTest

/// Tests for iMCP's OAuth authorization server for public access.
final class OAuthTests: XCTestCase {
    private let host = "mac-imcp.example.ts.net"
    private var resource: String { "https://\(host)/mcp" }
    private let redirect = "https://claude.ai/api/mcp/auth_callback"
    // The example from RFC 7636, appendix B.
    private let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    private let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private func makeAuthority(
        storage: InMemoryOAuthGrantStorage = InMemoryOAuthGrantStorage(),
        clock: Clock = Clock(),
        fetch: @escaping OAuthAuthority.MetadataFetch = { _ in throw URLError(.cannotFindHost) }
    ) -> OAuthAuthority {
        // Flood limits are off here; the tests that look at them build their own authority.
        OAuthAuthority(storage: storage, fetchMetadata: fetch, now: { clock.now }, floodLimits: .none)
    }

    /// Runs the authorization steps that the owner's approval completes, and returns a code.
    private func issueCode(
        _ authority: OAuthAuthority,
        client: OAuthClient,
        readOnly: Bool = true,
        resource requested: String? = nil,
        scope: String = OAuthScope.base
    ) throws -> String {
        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: client.redirectURIs[0],
                state: "s",
                challenge: challenge,
                resource: requested ?? resource,
                scope: scope
            )
        )
        let secret = authority.takePollSecret(forPending: request.id)
        XCTAssertEqual(authority.outcome(ofPending: request.id, pollSecret: secret), .waiting)
        authority.setDecision(.approved(readOnly: readOnly, code: request.verificationCode), for: request.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            XCTFail("Expected OAuth pending request to be approved")
            throw NSError(domain: "OAuthTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not approved"])
        }
        return code
    }

    private func register(_ authority: OAuthAuthority) throws -> OAuthClient {
        try authority.register(name: "Claude", redirectURIs: [redirect])
    }

    private func exchange(
        _ authority: OAuthAuthority,
        code: String,
        client: OAuthClient,
        verifier override: String? = nil,
        resource: String? = nil
    ) throws -> OAuthTokens {
        try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: client.redirectURIs[0],
            verifier: override ?? verifier,
            resource: resource,
            host: host
        )
    }

    // MARK: PKCE

    func testPKCEAcceptsOnlyS256Matches() {
        XCTAssertTrue(OAuthAuthority.verifyPKCE(verifier: verifier, challenge: challenge))
        // The plain method would send the verifier as the challenge.
        XCTAssertFalse(OAuthAuthority.verifyPKCE(verifier: verifier, challenge: verifier))
        XCTAssertFalse(OAuthAuthority.verifyPKCE(verifier: verifier + "a", challenge: challenge))
        XCTAssertFalse(OAuthAuthority.verifyPKCE(verifier: "short", challenge: challenge))
        XCTAssertFalse(OAuthAuthority.isValidChallenge(String(challenge.dropLast())))
    }

    func testCodeExchangeNeedsTheVerifier() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let code = try issueCode(authority, client: client)
        let wrong = String(repeating: "a", count: 43)
        XCTAssertThrowsError(try exchange(authority, code: code, client: client, verifier: wrong)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_grant")
        }
        // A failed attempt uses the code up.
        XCTAssertThrowsError(try exchange(authority, code: code, client: client))
    }

    // MARK: Redirect URIs

    func testRedirectURIRules() throws {
        for ok in [
            "https://claude.ai/cb", "http://localhost:3000/cb", "http://127.0.0.1:8080/cb", "http://[::1]:9/cb",
            "com.example.app:/callback", "com.example.app://oauth/callback", "io.github.some-app:/cb?x=1",
        ] {
            XCTAssertTrue(OAuthAuthority.isAllowedRedirectURI(ok), ok)
        }
        for bad in [
            "http://example.com/cb", "claude://callback", "https://claude.ai/cb#frag",
            "https://user@claude.ai/cb", "javascript:alert(1)", "https:///cb", "",
            // An app's own scheme must be reverse-DNS, without a fragment or a user name.
            "file:///etc/passwd", "data:text/html,x", "myapp:/cb", "com.example.app:/cb#frag", "com..example:/cb",
            "com.example.:/cb", "-com.example:/cb", "com.exa_mple:/cb", "com.example.app://user@host/cb",
        ] {
            XCTAssertFalse(OAuthAuthority.isAllowedRedirectURI(bad), bad)
        }
        let authority = makeAuthority()
        XCTAssertThrowsError(try authority.register(name: "x", redirectURIs: ["http://example.com/cb"]))
        XCTAssertThrowsError(try authority.register(name: "x", redirectURIs: []))
        // Gemini registers six redirect URIs across production/sandbox/test environments.
        let geminiURIs = [
            "https://oauth-redirect.googleusercontent.com/r/project-a",
            "https://oauth-redirect-sandbox.googleusercontent.com/r/project-a",
            "https://oauth-redirect-test.googleusercontent.com/r/project-a",
            "https://oauth-redirect.googleusercontent.com/a/project-a",
            "https://oauth-redirect-sandbox.googleusercontent.com/a/project-a",
            "https://oauth-redirect-test.googleusercontent.com/a/project-a",
        ]
        let gemini = try authority.register(name: "Google", redirectURIs: geminiURIs)
        XCTAssertEqual(gemini.redirectURIs, geminiURIs)
        XCTAssertEqual(
            KnownOAuthApp.match(redirectURI: geminiURIs[0], clientName: "Google")?.name,
            "Gemini"
        )
        let tooMany = (0 ... OAuthAuthority.maximumRedirectURIs).map { "https://example.com/cb/\($0)" }
        XCTAssertThrowsError(try authority.register(name: "x", redirectURIs: tooMany)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_redirect_uri")
        }
    }

    func testCustomSchemeRedirectShowsTheFullURIAndAWarning() throws {
        let uri = "com.example.app:/oauth/callback"
        let authority = makeAuthority()
        let client = try authority.register(name: "Native", redirectURIs: [uri])
        XCTAssertTrue(OAuthAuthority.redirectURI(uri, matches: client.redirectURIs[0]))
        // Only loopback ignores the port: a custom scheme matches exactly.
        XCTAssertFalse(OAuthAuthority.redirectURI("com.example.app:/oauth/other", matches: uri))
        XCTAssertFalse(OAuthAuthority.redirectURI("com.example.other:/oauth/callback", matches: uri))

        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: uri,
                state: "s",
                challenge: challenge,
                resource: resource
            )
        )
        XCTAssertEqual(request.redirectURI, uri)
        XCTAssertEqual(request.redirectHost, "com.example.app:")
        XCTAssertTrue(request.redirectsToCustomScheme)
        XCTAssertFalse(request.redirectsToThisMac)

        let secret = authority.takePollSecret(forPending: request.id)
        authority.setDecision(.approved(readOnly: true, code: request.verificationCode), for: request.id)
        guard
            case .approved(let target, let state, let code) = authority.outcome(
                ofPending: request.id,
                pollSecret: secret
            )
        else { return XCTFail("Not approved") }
        let response = OAuthEndpoints.redirect(to: target, parameters: ["code": code, "state": state])
        XCTAssertTrue(
            try XCTUnwrap(header(response, "Location")).hasPrefix("com.example.app:/oauth/callback?code=imcpx_")
        )

        // A web redirect carries no warning.
        let web = try XCTUnwrap(
            authority.beginPending(
                client: try register(authority),
                redirectURI: redirect,
                state: nil,
                challenge: challenge,
                resource: resource
            )
        )
        XCTAssertFalse(web.redirectsToCustomScheme)
        XCTAssertEqual(web.redirectHost, "claude.ai")
    }

    func testApprovalFlagsAnAppThatRegisteredItselfAndWasNeverApproved() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        func asked(_ client: OAuthClient) throws -> OAuthApprovalRequest {
            try XCTUnwrap(
                authority.beginPending(
                    client: client,
                    redirectURI: client.redirectURIs[0],
                    state: nil,
                    challenge: challenge,
                    resource: resource
                )
            )
        }
        let first = try asked(client)
        XCTAssertTrue(first.isNewSelfRegisteredApp)
        // Once the owner has approved a grant for the app, later requests carry no warning.
        let secret = authority.takePollSecret(forPending: first.id)
        authority.setDecision(.approved(readOnly: true, code: first.verificationCode), for: first.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: first.id, pollSecret: secret) else {
            return XCTFail("Not approved")
        }
        _ = try exchange(authority, code: code, client: client)
        XCTAssertFalse(try asked(client).isNewSelfRegisteredApp)
        // A client ID that is a URL wasn't registered through /register, and has its own line.
        let metadata = OAuthClient(id: "https://app.example/c.json", name: "App", redirectURIs: [redirect])
        XCTAssertFalse(try asked(metadata).isNewSelfRegisteredApp)
        XCTAssertEqual(
            OAuthApprovalRequest.newSelfRegisteredAppWarning,
            "New app that registered itself. Approve only if you just started connecting it."
        )
    }

    func testKnownOAuthAppsAreRecognizedByRedirectHost() {
        func app(_ uri: String, _ name: String = "x") -> KnownOAuthApp? {
            KnownOAuthApp.match(redirectURI: uri, clientName: name)
        }
        XCTAssertEqual(app("https://claude.ai/api/mcp/auth_callback")?.name, "Claude")
        XCTAssertEqual(app("https://claude.ai/api/mcp/auth_callback")?.client, .claudeAI)
        XCTAssertEqual(app("https://claude.ai/api/mcp/auth_callback", "Claude Duet")?.name, "Claude Duet")
        XCTAssertEqual(app("https://claude.ai/api/mcp/auth_callback", "Claude Duet")?.client, .claudeDuet)
        XCTAssertEqual(app("https://chatgpt.com/connector_platform_oauth_redirect")?.name, "ChatGPT")
        XCTAssertEqual(app("https://platform.openai.com/apps-manage/oauth")?.name, "ChatGPT")
        // A name never identifies a product, only the host does, and only over https, exactly.
        XCTAssertNil(app("https://evil.example/cb", "Claude"))
        XCTAssertNil(app("https://claude.ai.evil.example/cb", "Claude"))
        XCTAssertNil(app("https://evil.claude.ai/cb"))
        XCTAssertNil(app("http://claude.ai/cb"))
        XCTAssertNil(app("https://claude.ai@evil.example/cb"))
        XCTAssertNil(app("claude://claude.ai/cb"))
    }

    func testApprovalWarningsDependOnTheHost() {
        func request(_ uri: String, host: String, selfRegistered: Bool = true) -> OAuthApprovalRequest {
            OAuthApprovalRequest(
                id: "a",
                clientName: "Claude",
                redirectHost: host,
                usesMetadataDocument: false,
                redirectsToThisMac: OAuthAuthority.isLoopbackHost(host),
                redirectURI: uri,
                redirectsToCustomScheme: OAuthAuthority.usesCustomScheme(uri),
                isNewSelfRegisteredApp: selfRegistered
            )
        }
        // A claude.ai redirect proves nothing (anyone can register one), so it keeps the warning and the full URI.
        let claude = request("https://claude.ai/api/mcp/auth_callback", host: "claude.ai")
        XCTAssertEqual(claude.warnings, [OAuthApprovalRequest.newSelfRegisteredAppWarning])
        XCTAssertEqual(claude.displayedRedirect, "https://claude.ai/api/mcp/auth_callback")
        let unknown = request("https://tool.example/cb", host: "tool.example")
        XCTAssertEqual(unknown.warnings, [OAuthApprovalRequest.newSelfRegisteredAppWarning])
        XCTAssertEqual(unknown.displayedRedirect, "https://tool.example/cb")
        XCTAssertEqual(request("https://tool.example/cb", host: "tool.example", selfRegistered: false).warnings, [])
        XCTAssertEqual(request("http://127.0.0.1:8080/cb", host: "127.0.0.1").warnings.count, 2)
        XCTAssertEqual(request("cursor://oauth/cb", host: "oauth").warnings.count, 2)
    }

    func testLoopbackRedirectsMatchIgnoringOnlyThePort() async throws {
        // RFC 8252 section 7.3: the port may differ, nothing else may.
        for (registered, presented) in [
            ("http://127.0.0.1/cb", "http://127.0.0.1:51234/cb"),
            ("http://127.0.0.1:8080/cb", "http://127.0.0.1:51234/cb"),
            ("http://[::1]:1/cb?x=1", "http://[::1]:9999/cb?x=1"),
            ("http://localhost/cb", "http://localhost:3000/cb"),
        ] {
            XCTAssertTrue(OAuthAuthority.redirectURI(presented, matches: registered), presented)
        }
        for (registered, presented) in [
            ("http://127.0.0.1/cb", "http://127.0.0.1:51234/other"),
            ("http://127.0.0.1/cb", "http://127.0.0.1:51234/cb?x=1"),
            ("http://127.0.0.1/cb", "http://localhost:51234/cb"),
            ("http://127.0.0.1/cb", "http://[::1]:51234/cb"),
            ("http://127.0.0.1/cb", "https://127.0.0.1:51234/cb"),
            ("http://127.0.0.1/cb", "http://127.0.0.1:99999/cb"),
            ("http://127.0.0.1/cb", "http://127.0.0.1:0/cb"),
            ("http://127.0.0.1/cb", "http://127.0.0.1.evil.example:51234/cb"),
            ("http://127.0.0.1/cb", "http://user@127.0.0.1:51234/cb"),
            ("https://claude.ai/cb", "https://claude.ai:8443/cb"),
            ("https://claude.ai/cb", "https://claude.ai/cb/"),
        ] {
            XCTAssertFalse(OAuthAuthority.redirectURI(presented, matches: registered), presented)
        }

        let authority = makeAuthority()
        let client = try authority.register(name: "CLI", redirectURIs: ["http://127.0.0.1/cb"])
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        func query(_ uri: String) -> String {
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(uri))"
                + "&code_challenge=\(challenge)&code_challenge_method=S256&state=x"
        }
        let accepted = await endpoints.handle(get("/authorize", query: query("http://127.0.0.1:51234/cb")), host: host)
        XCTAssertEqual(accepted.statusCode, 200)
        let refused = await endpoints.handle(get("/authorize", query: query("http://127.0.0.1:51234/x")), host: host)
        XCTAssertEqual(refused.statusCode, 400)
        XCTAssertNil(header(refused, "Location"))

        // The code stays tied to the URI that was presented, so the token request must repeat it exactly.
        // The request above was denied, which cools that app down, so another registration makes the code.
        let second = try authority.register(name: "CLI", redirectURIs: ["http://127.0.0.1/cb"])
        let pending = try XCTUnwrap(
            authority.beginPending(
                client: second,
                redirectURI: "http://127.0.0.1:51234/cb",
                state: nil,
                challenge: challenge,
                resource: resource
            )
        )
        let secret = authority.takePollSecret(forPending: pending.id)
        authority.setDecision(.approved(readOnly: true, code: pending.verificationCode), for: pending.id)
        guard case .approved(let uri, _, let code) = authority.outcome(ofPending: pending.id, pollSecret: secret) else {
            return XCTFail("Not approved")
        }
        XCTAssertEqual(uri, "http://127.0.0.1:51234/cb")
        XCTAssertThrowsError(
            try authority.exchange(
                code: code,
                clientID: second.id,
                redirectURI: "http://127.0.0.1/cb",
                verifier: verifier,
                resource: nil,
                host: host
            )
        )
    }

    func testAuthorizeRefusesUnregisteredRedirectWithoutRedirecting() async throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        let query =
            "response_type=code&client_id=\(client.id)&redirect_uri=https%3A%2F%2Fevil.example%2Fcb"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=x"
        let response = await endpoints.handle(get("/authorize", query: query), host: host)
        XCTAssertEqual(response.statusCode, 400)
        XCTAssertNil(header(response, "Location"))
        // Even a prefix of a registered URI isn't a match.
        let prefixed = query.replacingOccurrences(
            of: "evil.example%2Fcb",
            with: "claude.ai%2Fapi%2Fmcp%2Fauth_callback%2Fx"
        )
        let second = await endpoints.handle(get("/authorize", query: prefixed), host: host)
        XCTAssertEqual(second.statusCode, 400)
    }

    func testAuthorizeErrorsShowAPageUntilTheOwnerHasApprovedTheApp() async throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        let base =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))&state=x"
        // An app that registered itself and was never approved can't use the error path to redirect a visitor.
        let before = await endpoints.handle(get("/authorize", query: base), host: host)
        XCTAssertEqual(before.statusCode, 400)
        XCTAssertNil(header(before, "Location"))
        XCTAssertTrue(String(decoding: try rawBody(before), as: UTF8.self).contains("PKCE"))
        // After the owner approves a grant, errors go back to the app as RFC 6749 describes.
        _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let after = await endpoints.handle(get("/authorize", query: base), host: host)
        XCTAssertEqual(after.statusCode, 302)
        XCTAssertTrue(header(after, "Location")?.contains("error=invalid_request") == true)
    }

    func testAuthorizeRequiresS256AndTheResource() async throws {
        let authority = makeAuthority()
        let client = try register(authority)
        _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        let base =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))&state=x"

        let plain = await endpoints.handle(
            get("/authorize", query: base + "&code_challenge=\(challenge)&code_challenge_method=plain"),
            host: host
        )
        XCTAssertTrue(header(plain, "Location")?.contains("error=invalid_request") == true)
        let none = await endpoints.handle(get("/authorize", query: base), host: host)
        XCTAssertTrue(header(none, "Location")?.contains("error=invalid_request") == true)
        let other = await endpoints.handle(
            get(
                "/authorize",
                query: base
                    + "&code_challenge=\(challenge)&code_challenge_method=S256&resource=https%3A%2F%2Fother.example%2Fmcp"
            ),
            host: host
        )
        XCTAssertTrue(header(other, "Location")?.contains("error=invalid_target") == true)
        XCTAssertTrue(header(other, "Location")?.contains("state=x") == true)
    }

    // MARK: Codes

    func testCodeWorksOnceAndExpires() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)

        let code = try issueCode(authority, client: client)
        let tokens = try exchange(authority, code: code, client: client)
        XCTAssertTrue(tokens.accessToken.hasPrefix(OAuthAuthority.accessPrefix))
        XCTAssertEqual(tokens.expiresIn, 3600)
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))

        // Using the code again fails, and ends the grant that it created.
        XCTAssertThrowsError(try exchange(authority, code: code, client: client))
        XCTAssertNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertTrue(authority.allGrants.isEmpty)

        let late = try issueCode(authority, client: client)
        clock.advance(OAuthAuthority.codeLifetime + 1)
        XCTAssertThrowsError(try exchange(authority, code: late, client: client)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_grant")
        }
    }

    func testCodeBelongsToItsClientAndRedirect() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let other = try authority.register(name: "Other", redirectURIs: ["https://other.example/cb"])
        let code = try issueCode(authority, client: client)
        XCTAssertThrowsError(
            try authority.exchange(
                code: code,
                clientID: other.id,
                redirectURI: client.redirectURIs[0],
                verifier: verifier,
                resource: nil,
                host: host
            )
        )
        let again = try issueCode(authority, client: client)
        XCTAssertThrowsError(
            try authority.exchange(
                code: again,
                clientID: client.id,
                redirectURI: "https://claude.ai/other",
                verifier: verifier,
                resource: nil,
                host: host
            )
        )
    }

    // MARK: Refresh tokens

    func testRefreshRotatesAndReuseEndsTheGrant() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = makeAuthority(storage: storage, clock: clock)
        let client = try register(authority)
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)

        let second = try authority.refresh(
            refreshToken: first.refreshToken,
            clientID: client.id,
            resource: resource,
            host: host
        )
        XCTAssertNotEqual(second.refreshToken, first.refreshToken)
        XCTAssertNotNil(authority.authenticate(accessToken: second.accessToken, resource: resource))

        // Only hashes are saved.
        let saved = try JSONEncoder().encode(storage.grants)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(second.refreshToken))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(first.refreshToken))

        // The replaced token comes back after the grace window: someone kept a copy, so the whole grant ends.
        clock.advance(OAuthAuthority.refreshGraceWindow + 1)
        XCTAssertThrowsError(
            try authority.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        XCTAssertNil(authority.authenticate(accessToken: second.accessToken, resource: resource))
        XCTAssertThrowsError(
            try authority.refresh(refreshToken: second.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        XCTAssertTrue(storage.grants.isEmpty)
    }

    func testRefreshNeedsTheSameClient() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let other = try authority.register(name: "Other", redirectURIs: ["https://other.example/cb"])
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        XCTAssertThrowsError(
            try authority.refresh(refreshToken: tokens.refreshToken, clientID: other.id, resource: nil, host: host)
        )
        // A client mix-up doesn't end the real client's grant.
        XCTAssertNoThrow(
            try authority.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testAccessTokensExpire() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        clock.advance(OAuthAuthority.accessTokenLifetime - 1)
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        clock.advance(2)
        XCTAssertNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        // The refresh token still works, because access lasts until revoked.
        XCTAssertNoThrow(
            try authority.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    // MARK: Resource binding

    func testTokensWorkOnlyForTheirResource() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertNil(authority.authenticate(accessToken: tokens.accessToken, resource: "https://other.example/mcp"))
        // A token that a person created in Settings isn't an OAuth token.
        XCTAssertNil(authority.authenticate(accessToken: AccessToken.makeSecret(), resource: resource))
    }

    func testResourceIndicatorForms() {
        let canonical = "https://\(host)/mcp"
        for ok in [nil, canonical, "https://\(host)", "https://\(host)/", "HTTPS://MAC-IMCP.EXAMPLE.TS.NET/mcp"] {
            XCTAssertEqual(OAuthAuthority.canonicalResource(ok, host: host), canonical, ok ?? "nil")
        }
        for bad in [
            "https://other.example/mcp", "http://\(host)/mcp", "https://\(host)/other", "https://\(host)/mcp?x=1",
            "https://\(host)/mcp#f", "https://\(host):8443/mcp", "mac-imcp",
        ] {
            XCTAssertNil(OAuthAuthority.canonicalResource(bad, host: host), bad)
        }
    }

    func testExchangeWithAnotherResourceFails() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let code = try issueCode(authority, client: client)
        XCTAssertThrowsError(try exchange(authority, code: code, client: client, resource: "https://other.example/mcp"))
        {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_target")
        }
    }

    // MARK: Revocation

    func testRevokingEndsEveryToken() throws {
        let storage = InMemoryOAuthGrantStorage()
        let authority = makeAuthority(storage: storage)
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let grant = try XCTUnwrap(authority.allGrants.first)
        XCTAssertEqual(grant.clientName, "Claude")
        XCTAssertEqual(grant.redirectHost, "claude.ai")
        XCTAssertEqual(grant.permissions, .readOnly)

        try authority.revoke(id: grant.id)
        XCTAssertNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertThrowsError(
            try authority.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        XCTAssertNil(authority.grant(id: grant.id))
        XCTAssertTrue(storage.grants.isEmpty)
    }

    func testRevokingStaysEffectiveWhenTheSaveFails() throws {
        let storage = InMemoryOAuthGrantStorage()
        let authority = makeAuthority(storage: storage)
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let grant = try XCTUnwrap(authority.allGrants.first)

        storage.failsToSave = true
        XCTAssertThrowsError(try authority.revoke(id: grant.id))
        XCTAssertNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertThrowsError(
            try authority.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testGrantsSurviveARestartButAccessTokensDoNot() throws {
        let storage = InMemoryOAuthGrantStorage()
        let first = makeAuthority(storage: storage)
        let client = try register(first)
        let tokens = try exchange(first, code: try issueCode(first, client: client), client: client)

        let restarted = makeAuthority(storage: storage)
        XCTAssertNil(restarted.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertNoThrow(
            try restarted.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testConnectingAgainReplacesTheEarlierGrant() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let second = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        XCTAssertEqual(authority.allGrants.count, 1)
        XCTAssertNil(authority.authenticate(accessToken: first.accessToken, resource: resource))
        XCTAssertNotNil(authority.authenticate(accessToken: second.accessToken, resource: resource))
    }

    // MARK: Endpoints

    func testMetadataDocuments() async throws {
        let endpoints = OAuthEndpoints(authority: makeAuthority())
        for path in OAuthEndpoints.protectedResourcePaths {
            let response = await endpoints.handle(get(path), host: host)
            let json = try body(response)
            XCTAssertEqual(json["resource"] as? String, resource)
            XCTAssertEqual(json["authorization_servers"] as? [String], ["https://\(host)"])
        }
        let response = await endpoints.handle(get("/.well-known/oauth-authorization-server"), host: host)
        let json = try body(response)
        XCTAssertEqual(json["issuer"] as? String, "https://\(host)")
        XCTAssertEqual(json["code_challenge_methods_supported"] as? [String], ["S256"])
        XCTAssertEqual(json["token_endpoint"] as? String, "https://\(host)/token")
        XCTAssertEqual(json["registration_endpoint"] as? String, "https://\(host)/register")
        XCTAssertEqual(json["token_endpoint_auth_methods_supported"] as? [String], ["none"])
        XCTAssertEqual(json["client_id_metadata_document_supported"] as? Bool, true)
    }

    func testFullFlowThroughTheEndpoints() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(500))
        let asked = LockedBox<OAuthApprovalRequest?>(nil)
        endpoints.setApprovalHandler { request in
            asked.value = request
            return .approved(readOnly: false, code: request.verificationCode)
        }

        let registration = await endpoints.handle(
            post(
                "/register",
                json: ["client_name": "Claude", "redirect_uris": [redirect], "token_endpoint_auth_method": "none"]
            ),
            host: host
        )
        XCTAssertEqual(registration.statusCode, 201)
        let clientID = try XCTUnwrap(try body(registration)["client_id"] as? String)

        let query =
            "response_type=code&client_id=\(clientID)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=a%2Bb&resource=\(OAuthEndpoints.formEncode(resource))"
        let waiting = await endpoints.handle(get("/authorize", query: query), host: host)
        XCTAssertEqual(waiting.statusCode, 200)
        let page = String(decoding: try rawBody(waiting), as: UTF8.self)
        XCTAssertTrue(page.contains("http-equiv=\"refresh\""))
        XCTAssertTrue(page.contains("Claude"))
        // Wait for the spawned approval task to invoke the handler before reading `asked`.
        for _ in 0 ..< 100 where asked.value == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(asked.value?.redirectHost, "claude.ai")

        let pendingID = try XCTUnwrap(asked.value?.id)
        let cookie = try XCTUnwrap(header(waiting, "Set-Cookie"))
        for attribute in ["HttpOnly", "Secure", "SameSite=Lax", "Path=/authorize"] {
            XCTAssertTrue(cookie.contains(attribute), cookie)
        }
        let cookieHeader = String(try XCTUnwrap(cookie.split(separator: ";").first))
        // Only the page shows the code. The owner's prompt asks for it and never contains it.
        let code6 = try XCTUnwrap(asked.value?.verificationCode)
        XCTAssertTrue(ConfirmationCode.isWellFormed(code6))
        XCTAssertTrue(page.contains(ConfirmationCode.grouped(code6)))
        let prompt = try XCTUnwrap(asked.value?.confirmationPrompt)
        XCTAssertFalse(prompt.contains(code6))
        XCTAssertFalse(prompt.contains(ConfirmationCode.grouped(code6)))
        XCTAssertEqual(asked.value?.redirectURI, redirect)
        XCTAssertEqual(asked.value?.clientID, clientID)
        // A poll without the cookie, or with another secret, gets nothing.
        let bare = await endpoints.handle(get("/authorize", query: "pending=\(pendingID)"), host: host)
        XCTAssertEqual(bare.statusCode, 400)
        XCTAssertNil(header(bare, "Location"))
        let wrong = await endpoints.handle(
            get("/authorize", query: "pending=\(pendingID)", cookie: "imcp_\(pendingID)=nope"),
            host: host
        )
        XCTAssertNil(header(wrong, "Location"))
        let done = await endpoints.handle(
            get("/authorize", query: "pending=\(pendingID)", cookie: cookieHeader),
            host: host
        )
        XCTAssertEqual(done.statusCode, 302)
        let location = try XCTUnwrap(header(done, "Location"))
        let components = try XCTUnwrap(URLComponents(string: location))
        XCTAssertEqual(components.host, "claude.ai")
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["state"], "a+b")
        XCTAssertEqual(items["iss"], "https://\(host)")
        let code = try XCTUnwrap(items["code"])
        // A finished request can't be replayed.
        let replay = await endpoints.handle(
            get("/authorize", query: "pending=\(pendingID)", cookie: cookieHeader),
            host: host
        )
        XCTAssertEqual(replay.statusCode, 400)

        let tokenResponse = await endpoints.handle(
            post(
                "/token",
                form: [
                    "grant_type": "authorization_code", "code": code, "client_id": clientID,
                    "redirect_uri": redirect, "code_verifier": verifier, "resource": resource,
                ]
            ),
            host: host
        )
        XCTAssertEqual(tokenResponse.statusCode, 200)
        XCTAssertEqual(header(tokenResponse, "Cache-Control"), "no-store")
        let tokens = try body(tokenResponse)
        XCTAssertEqual(tokens["token_type"] as? String, "Bearer")
        let access = try XCTUnwrap(tokens["access_token"] as? String)
        XCTAssertEqual(authority.authenticate(accessToken: access, resource: resource)?.permissions, .allTools)

        let refreshed = await endpoints.handle(
            post(
                "/token",
                form: [
                    "grant_type": "refresh_token", "refresh_token": try XCTUnwrap(tokens["refresh_token"] as? String),
                    "client_id": clientID,
                ]
            ),
            host: host
        )
        XCTAssertEqual(refreshed.statusCode, 200)
    }

    func testDenialRedirectsWithAnErrorOnlyForAnApprovedApp() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(500))
        endpoints.setApprovalHandler { _ in .denied }
        let client = try register(authority)
        _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let query =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=z"
        let waiting = await endpoints.handle(get("/authorize", query: query), host: host)
        let page = String(decoding: try rawBody(waiting), as: UTF8.self)
        let pendingID = try XCTUnwrap(page.components(separatedBy: "pending=").dropFirst().first?.prefix { $0 != "\"" })
        let cookie = String(try XCTUnwrap(header(waiting, "Set-Cookie")?.split(separator: ";").first))
        let done = await endpoints.handle(get("/authorize", query: "pending=\(pendingID)", cookie: cookie), host: host)
        let location = try XCTUnwrap(header(done, "Location"))
        XCTAssertTrue(location.contains("error=access_denied"), location)
        XCTAssertTrue(location.contains("state=z"), location)
    }

    func testDenialShowsAPageForAnAppTheOwnerNeverApproved() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(500))
        endpoints.setApprovalHandler { _ in .denied }
        let client = try register(authority)
        let query =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=z"
        let waiting = await endpoints.handle(get("/authorize", query: query), host: host)
        let page = String(decoding: try rawBody(waiting), as: UTF8.self)
        let pendingID = try XCTUnwrap(page.components(separatedBy: "pending=").dropFirst().first?.prefix { $0 != "\"" })
        let cookie = String(try XCTUnwrap(header(waiting, "Set-Cookie")?.split(separator: ";").first))
        let done = await endpoints.handle(get("/authorize", query: "pending=\(pendingID)", cookie: cookie), host: host)
        XCTAssertEqual(done.statusCode, 400)
        XCTAssertNil(header(done, "Location"))
    }

    func testPendingRequestExpires() async throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)
        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: redirect,
                state: nil,
                challenge: challenge,
                resource: resource
            )
        )
        let secret = authority.takePollSecret(forPending: request.id)
        clock.advance(OAuthAuthority.pendingLifetime + 1)
        guard case .denied = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            return XCTFail("Expected denied")
        }
    }

    func testFailedTokenRequestsAreThrottledButGoodOnesAreNot() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority)
        let client = try register(authority)
        let bad = post(
            "/token",
            form: [
                "grant_type": "refresh_token", "refresh_token": "imcprt_nope", "client_id": client.id,
            ]
        )
        var statuses: [Int] = []
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 2 {
            statuses.append(await endpoints.handle(bad, host: host).statusCode)
        }
        XCTAssertEqual(statuses.first, 400)
        XCTAssertEqual(statuses.last, 429)

        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let good = await endpoints.handle(
            post(
                "/token",
                form: [
                    "grant_type": "refresh_token", "refresh_token": tokens.refreshToken, "client_id": client.id,
                ]
            ),
            host: host
        )
        XCTAssertEqual(good.statusCode, 200)
    }

    func testTokenEndpointRejectsOtherGrantsAndJSON() async throws {
        let endpoints = OAuthEndpoints(authority: makeAuthority())
        let password = await endpoints.handle(
            post("/token", form: ["grant_type": "password", "client_id": "x"]),
            host: host
        )
        XCTAssertEqual(try body(password)["error"] as? String, "unsupported_grant_type")
        var json = post("/token", form: [:])
        json.headers["Content-Type"] = "application/json"
        let response = await endpoints.handle(json, host: host)
        XCTAssertEqual(response.statusCode, 400)
        let wrongMethod = await endpoints.handle(get("/token"), host: host)
        XCTAssertEqual(wrongMethod.statusCode, 405)
    }

    func testRegistrationIsLimited() async throws {
        let endpoints = OAuthEndpoints(authority: makeAuthority())
        var last = 0
        for _ in 0 ..< 25 {
            last = await endpoints.handle(post("/register", json: ["redirect_uris": [redirect]]), host: host).statusCode
        }
        XCTAssertEqual(last, 429)
        let bad = OAuthEndpoints(authority: makeAuthority())
        let response = await bad.handle(
            post("/register", json: ["redirect_uris": ["http://evil.example/cb"]]),
            host: host
        )
        XCTAssertEqual(try body(response)["error"] as? String, "invalid_redirect_uri")
    }

    // MARK: Client ID Metadata Documents

    func testMetadataDocumentMustNameItsOwnURL() throws {
        let url = "https://app.example/client.json"
        func document(_ id: String, uris: [String] = ["https://app.example/cb"], method: String? = nil) -> Data {
            var object: [String: Any] = ["client_id": id, "client_name": "App", "redirect_uris": uris]
            if let method { object["token_endpoint_auth_method"] = method }
            return try! JSONSerialization.data(withJSONObject: object)
        }
        XCTAssertEqual(OAuthAuthority.parseMetadataDocument(document(url), url: url)?.name, "App")
        XCTAssertNil(OAuthAuthority.parseMetadataDocument(document("https://evil.example/c.json"), url: url))
        XCTAssertNil(OAuthAuthority.parseMetadataDocument(document(url, uris: ["http://evil.example/cb"]), url: url))
        XCTAssertNil(OAuthAuthority.parseMetadataDocument(document(url, method: "client_secret_basic"), url: url))
        XCTAssertNil(OAuthAuthority.metadataURL(for: "https://app.example"))
        XCTAssertNil(OAuthAuthority.metadataURL(for: "https://app.example/c.json?x=1"))
        XCTAssertNil(OAuthAuthority.metadataURL(for: "http://app.example/c.json"))
    }

    func testResolvingAMetadataClientCachesTheFetch() async throws {
        let url = "https://app.example/client.json"
        let fetches = LockedBox(0)
        let document = try JSONSerialization.data(withJSONObject: [
            "client_id": url, "client_name": "App", "redirect_uris": ["https://app.example/cb"],
        ])
        let authority = makeAuthority(fetch: { _ in
            fetches.value += 1
            return document
        })
        let first = await authority.resolveClient(id: url)
        let second = await authority.resolveClient(id: url)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first?.redirectURIs, ["https://app.example/cb"])
        XCTAssertEqual(fetches.value, 1)
        let unknown = await authority.resolveClient(id: "imcpc_unknown")
        XCTAssertNil(unknown)
    }

    func testMetadataFetchRefusesPrivateTargets() {
        for name in [
            "localhost", "127.0.0.1", "10.0.0.1", "intranet", "printer.local", "mac.ts.net", "a.internal", "1.2.3.4",
        ] {
            XCTAssertFalse(ClientMetadataFetcher.isPublicName(name), name)
        }
        XCTAssertTrue(ClientMetadataFetcher.isPublicName("app.example.com"))
        for address in [
            [127, 0, 0, 1], [10, 1, 1, 1], [100, 64, 0, 1], [169, 254, 1, 1], [172, 16, 0, 1], [192, 168, 1, 1],
            [0, 0, 0, 0],
        ] {
            XCTAssertFalse(ClientMetadataFetcher.isPublicIPv4(address.map(UInt8.init)), "\(address)")
        }
        XCTAssertTrue(ClientMetadataFetcher.isPublicIPv4([8, 8, 8, 8]))
        let loopback = [UInt8](repeating: 0, count: 15) + [1]
        let mapped = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 127, 0, 0, 1]
        let unique = [0xFD] + [UInt8](repeating: 0, count: 15)
        for address in [loopback, mapped, unique] {
            XCTAssertFalse(ClientMetadataFetcher.isPublicIPv6(address))
        }
        XCTAssertTrue(
            ClientMetadataFetcher.isPublicIPv6([0x26, 0x06, 0x47, 0x00] + [UInt8](repeating: 0, count: 11) + [0x11])
        )
    }

    func testMetadataFetchBlocksTranslationAndTunnelRanges() {
        func v6(_ prefix: [UInt8], last: UInt8 = 1) -> [UInt8] {
            prefix + [UInt8](repeating: 0, count: 15 - prefix.count) + [last]
        }
        let blocked: [[UInt8]] = [
            v6([0x00, 0x64, 0xFF, 0x9B], last: 7),  // 64:ff9b::/96
            [0x00, 0x64, 0xFF, 0x9B] + [0, 0, 0, 0, 0, 0, 0, 0] + [10, 0, 0, 1],  // NAT64 to 10.0.0.1
            [0x00, 0x64, 0xFF, 0x9B, 0x00, 0x01] + [UInt8](repeating: 0xAB, count: 10),  // 64:ff9b:1::/48
            [0x20, 0x02, 0x0A, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 10),  // 2002::/16
            [0xFE, 0xC0] + [UInt8](repeating: 0, count: 14),  // fec0::/10
            [0xFE, 0xFF] + [UInt8](repeating: 1, count: 14),
            [UInt8](repeating: 0, count: 12) + [8, 8, 8, 8],  // ::/96, IPv4-compatible
            [UInt8](repeating: 0, count: 16),
        ]
        for address in blocked {
            XCTAssertFalse(ClientMetadataFetcher.isPublicIPv6(address), "\(address)")
            XCTAssertFalse(ClientMetadataFetcher.isPublic(bytes: address))
        }
        // Neighbors outside the ranges stay reachable.
        XCTAssertTrue(
            ClientMetadataFetcher.isPublicIPv6([0x00, 0x64, 0xFF, 0x9B, 0x00, 0x02] + [UInt8](repeating: 1, count: 10))
        )
        XCTAssertTrue(ClientMetadataFetcher.isPublicIPv6([0x20, 0x03] + [UInt8](repeating: 1, count: 14)))
    }

    func testMetadataFetchConnectsToTheCheckedAddress() async throws {
        let pinned: [UInt8] = [93, 184, 216, 34]
        let seen = LockedBox<[(String, [UInt8], String)]>([])
        let url = try XCTUnwrap(URL(string: "https://app.example.com/meta.json?x=1"))
        let data = try await ClientMetadataFetcher.fetch(
            url,
            resolve: { _ in [pinned, [1, 1, 1, 1]] },
            transport: { host, address, request in
                seen.value.append((host, address, String(decoding: request, as: UTF8.self)))
                return Data("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"a\":1}".utf8)
            }
        )
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"a\":1}")
        XCTAssertEqual(seen.value.count, 1)
        XCTAssertEqual(seen.value[0].0, "app.example.com")
        XCTAssertEqual(seen.value[0].1, pinned)
        XCTAssertTrue(seen.value[0].2.hasPrefix("GET /meta.json?x=1 HTTP/1.0\r\nHost: app.example.com\r\n"))
    }

    func testMetadataFetchKeepsEncodedLineBreaksOutOfTheRequest() async throws {
        let seen = LockedBox<[String]>([])
        let url = try XCTUnwrap(URL(string: "https://app.example.com/m%0D%0AX-Evil:%201.json?q=%0D%0A"))
        _ = try await ClientMetadataFetcher.fetch(
            url,
            resolve: { _ in [[93, 184, 216, 34]] },
            transport: { _, _, request in
                seen.value.append(String(decoding: request, as: UTF8.self))
                return Data("HTTP/1.0 200 OK\r\n\r\n{}".utf8)
            }
        )
        let request = try XCTUnwrap(seen.value.first)
        XCTAssertTrue(request.hasPrefix("GET /m%0D%0AX-Evil:%201.json?q=%0D%0A HTTP/1.0\r\nHost: app.example.com\r\n"))
        XCTAssertFalse(request.contains("\r\nX-Evil"))
    }

    func testMetadataFetchRefusesWhenAnyAddressIsPrivateOrTheAnswerIsNotOK() async throws {
        let url = try XCTUnwrap(URL(string: "https://app.example.com/meta.json"))
        let called = LockedBox(false)
        let transport: ClientMetadataFetcher.Transport = { _, _, _ in
            called.value = true
            return Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/\r\n\r\n".utf8)
        }
        do {
            _ = try await ClientMetadataFetcher.fetch(
                url,
                resolve: { _ in [[8, 8, 8, 8], [10, 0, 0, 1]] },
                transport: transport
            )
            XCTFail("Expected a refusal")
        } catch is ClientMetadataFetcher.Refused {}
        XCTAssertFalse(called.value)
        do {
            _ = try await ClientMetadataFetcher.fetch(url, resolve: { _ in [[8, 8, 8, 8]] }, transport: transport)
            XCTFail("Expected a refusal")
        } catch is ClientMetadataFetcher.Refused {}
    }

    // MARK: Abuse limits

    private func pendingRequest(
        _ authority: OAuthAuthority,
        _ client: OAuthClient,
        remote: String = ""
    ) -> OAuthAuthority.PendingStart {
        authority.startPending(
            client: client,
            redirectURI: client.redirectURIs[0],
            state: nil,
            challenge: challenge,
            resource: resource,
            remote: remote
        )
    }

    func testRegistrationAndAuthorizationLimitsCountEachSenderOnItsOwn() {
        let authority = makeAuthority()
        var wait: Int?
        for _ in 0 ..< 25 { wait = authority.admitRegistration(remote: "v4:junk") }
        XCTAssertNotNil(wait)
        XCTAssertNil(authority.admitRegistration(remote: "v4:real"))
        for _ in 0 ..< 12 { wait = authority.admitAuthorization(remote: "v4:junk") }
        XCTAssertNotNil(wait)
        XCTAssertNil(authority.admitAuthorization(remote: "v4:real"))
        // Senders whose address is unknown still share one count.
        for _ in 0 ..< 12 { wait = authority.admitAuthorization() }
        XCTAssertNotNil(wait)
        XCTAssertNotNil(authority.admitAuthorization())
    }

    func testKeyedLimiterForgetsIdleSendersAndBoundsItsTable() {
        var limiter = KeyedAuthLimiter(maximumFailures: 2, window: 60, blockDuration: 60, maximumKeys: 3)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for key in ["a", "b", "c"] { limiter.recordFailure(key: key, now: start) }
        // The table is full of senders with a recent failure, so a new one shares the overflow count.
        limiter.recordFailure(key: "d", now: start)
        limiter.recordFailure(key: "e", now: start)
        XCTAssertNotNil(limiter.retryAfter(key: KeyedAuthLimiter.overflowKey, now: start))
        XCTAssertNil(limiter.retryAfter(key: "a", now: start))
        // After the window passes, the old senders are dropped and a new one gets its own count.
        let later = start.addingTimeInterval(200)
        limiter.recordFailure(key: "f", now: later)
        XCTAssertNil(limiter.retryAfter(key: "f", now: later))
    }

    func testRegistrationNeverEvictsAClientThatHasAGrant() async throws {
        let authority = makeAuthority()
        let connected = try register(authority)
        _ = try exchange(authority, code: try issueCode(authority, client: connected), client: connected)
        for _ in 1 ..< OAuthAuthority.maximumRegisteredClients { _ = try register(authority) }
        // The table is full. The next registration drops an unused one, not the connected client.
        _ = try register(authority)
        _ = try register(authority)
        let resolved = await authority.resolveClient(id: connected.id)
        XCTAssertEqual(resolved?.id, connected.id)
    }

    func testRegistrationIsRefusedWhenEveryClientHasAGrant() throws {
        let authority = makeAuthority()
        for _ in 0 ..< OAuthAuthority.maximumRegisteredClients {
            let client = try register(authority)
            _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        }
        XCTAssertThrowsError(try register(authority)) { error in
            XCTAssertEqual((error as? OAuthError)?.status, 503)
        }
    }

    func testDenialSilencesLaterRequestsFromTheSameAppAndSender() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)
        guard case .started(let first, _) = pendingRequest(authority, client, remote: "v4:a") else {
            return XCTFail("Expected a started request")
        }
        authority.setDecision(.denied, for: first.id)
        XCTAssertEqual(pendingRequest(authority, client, remote: "v4:a"), .coolingDown)
        // Another sender, or another app, still gets a prompt.
        guard case .started = pendingRequest(authority, client, remote: "v4:b") else {
            return XCTFail("Another sender should be asked")
        }
        let other = try register(authority)
        guard case .started = pendingRequest(authority, other, remote: "v4:a") else {
            return XCTFail("Another app should be asked")
        }
        clock.advance(OAuthAuthority.denialCooldown + 1)
        guard case .started = pendingRequest(authority, client, remote: "v4:a") else {
            return XCTFail("The cooldown should end")
        }
    }

    func testUnknownSendersAreKeyedByClientIDSoOneAppHoldsOneRequest() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        guard case .started(let first, _) = pendingRequest(authority, client) else {
            return XCTFail("Expected a started request")
        }
        // A flood of requests that reuse one client_id replaces the earlier request each time.
        guard case .started(let second, let superseded) = pendingRequest(authority, client) else {
            return XCTFail("Expected a started request")
        }
        XCTAssertEqual(superseded, [first.id])
        // A denial cools that app down, even with no sender address.
        authority.setDecision(.denied, for: second.id)
        XCTAssertEqual(pendingRequest(authority, client), .coolingDown)
        // Another app is not affected.
        let other = try register(authority)
        guard case .started = pendingRequest(authority, other) else {
            return XCTFail("Another app should be asked")
        }
    }

    func testNewRequestReplacesTheEarlierOneFromTheSameAppAndSender() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        guard case .started(let first, let none) = pendingRequest(authority, client, remote: "v4:a") else {
            return XCTFail("Expected a started request")
        }
        XCTAssertTrue(none.isEmpty)
        let firstSecret = authority.takePollSecret(forPending: first.id)
        guard case .started(let second, let superseded) = pendingRequest(authority, client, remote: "v4:a") else {
            return XCTFail("Expected a started request")
        }
        XCTAssertEqual(superseded, [first.id])
        XCTAssertEqual(authority.outcome(ofPending: first.id, pollSecret: firstSecret), .unknown)
        // Closing the replaced prompt isn't a denial, so the new request isn't silenced.
        authority.setDecision(.denied, for: first.id)
        let secondSecret = authority.takePollSecret(forPending: second.id)
        XCTAssertEqual(authority.outcome(ofPending: second.id, pollSecret: secondSecret), .waiting)
    }

    func testOneSenderCannotFillTheWaitingList() throws {
        let authority = makeAuthority()
        var started = 0
        for _ in 0 ..< OAuthAuthority.maximumPendingPerRemote + 3 {
            let client = try register(authority)
            if case .started = pendingRequest(authority, client, remote: "v4:junk") { started += 1 }
        }
        XCTAssertEqual(started, OAuthAuthority.maximumPendingPerRemote)
        let real = try register(authority)
        guard case .started = pendingRequest(authority, real, remote: "v4:real") else {
            return XCTFail("Another sender should still get in")
        }
    }

    func testAuthorizeAnswersAccessDeniedWithoutAskingAfterADenial() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(500))
        let asked = LockedBox(0)
        let canceled = LockedBox<[String]>([])
        endpoints.setApprovalHandler { _ in
            asked.value += 1
            return .denied
        }
        endpoints.setCancelHandler { canceled.value.append($0) }
        let client = try register(authority)
        _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let query =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=z&resource=\(OAuthEndpoints.formEncode(resource))"
        let waiting = await endpoints.handle(get("/authorize", query: query), host: host, remote: "v4:a")
        XCTAssertEqual(waiting.statusCode, 200)
        for _ in 0 ..< 100 where asked.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // Let the denial reach the authority.
        try await Task.sleep(for: .milliseconds(100))

        let again = await endpoints.handle(get("/authorize", query: query), host: host, remote: "v4:a")
        XCTAssertEqual(again.statusCode, 302)
        XCTAssertTrue(try XCTUnwrap(header(again, "Location")).contains("error=access_denied"))
        XCTAssertEqual(asked.value, 1)

        // A different sender still gets a prompt, and a retry from it closes its earlier prompt.
        let other = await endpoints.handle(get("/authorize", query: query), host: host, remote: "v4:b")
        XCTAssertEqual(other.statusCode, 200)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked.value, 2)
    }

    func testAuthorizeLimitDoesNotCountOtherSenders() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority)
        let client = try register(authority)
        // A known client and redirect, but no response_type: counted, then refused.
        let counted = "client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
        var junkStatus = 0
        for _ in 0 ..< 12 {
            junkStatus = await endpoints.handle(get("/authorize", query: counted), host: host, remote: "v4:junk")
                .statusCode
        }
        XCTAssertEqual(junkStatus, 429)
        let real = await endpoints.handle(get("/authorize", query: counted), host: host, remote: "v4:real")
        XCTAssertEqual(real.statusCode, 400)
    }

    func testUnknownClientsDoNotSpendTheSharedBudget() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority)
        // Requests without a sender address share one budget; ones for an unknown client never touch it.
        for _ in 0 ..< 30 {
            let junk = await endpoints.handle(get("/authorize", query: "client_id=x"), host: host)
            XCTAssertEqual(junk.statusCode, 400)
        }
        let client = try register(authority)
        let counted = "client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
        let real = await endpoints.handle(get("/authorize", query: counted), host: host)
        XCTAssertEqual(real.statusCode, 400, "Refused for its missing response_type, not rate-limited")
    }

    func testMetadataFetchGivesUpWhenNameLookupHangs() async throws {
        let url = try XCTUnwrap(URL(string: "https://app.example.com/meta.json"))
        let started = ContinuousClock.now
        do {
            _ = try await ClientMetadataFetcher.fetch(
                url,
                deadline: .milliseconds(200),
                resolve: { _ in
                    // A lookup that ignores cancellation, like getaddrinfo.
                    await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
                    return []
                },
                transport: { _, _, _ in Data() }
            )
            XCTFail("Expected a refusal")
        } catch is ClientMetadataFetcher.Refused {}
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testMetadataFetchDeadlineCoversASlowTransport() async throws {
        let url = try XCTUnwrap(URL(string: "https://app.example.com/meta.json"))
        do {
            _ = try await ClientMetadataFetcher.fetch(
                url,
                deadline: .milliseconds(200),
                resolve: { _ in [[8, 8, 8, 8]] },
                transport: { _, _, _ in
                    try await Task.sleep(for: .seconds(30))
                    return Data()
                }
            )
            XCTFail("Expected a refusal")
        } catch is ClientMetadataFetcher.Refused {}
    }

    // MARK: Last used

    func testLastUsedIsSavedOnceSoonAfterUse() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        // A long delay, so the test flushes by hand.
        let authority = OAuthAuthority(
            storage: storage,
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            lastUsedSaveDelay: 3600
        )
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        XCTAssertNil(storage.grants.first?.lastUsedAt)
        let saves = storage.saveCount

        // Using the grant changes it in memory only, however often it is used.
        for _ in 0 ..< 5 {
            clock.advance(1)
            XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        }
        XCTAssertNil(storage.grants.first?.lastUsedAt)
        XCTAssertEqual(storage.saveCount, saves)

        // One save carries the latest use, and nothing is left to save after it.
        authority.flushLastUsed()
        XCTAssertEqual(storage.saveCount, saves + 1)
        XCTAssertEqual(storage.grants.first?.lastUsedAt, clock.now)
        authority.flushLastUsed()
        XCTAssertEqual(storage.saveCount, saves + 1)

        // A restart finds the time.
        let restarted = makeAuthority(storage: storage, clock: clock)
        XCTAssertEqual(restarted.allGrants.first?.lastUsedAt, clock.now)
    }

    func testLastUsedSaveRunsByItselfAfterTheDelay() async throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = OAuthAuthority(
            storage: storage,
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            lastUsedSaveDelay: 0.05
        )
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let saves = storage.saveCount
        let changes = LockedBox(0)
        authority.setChangeHandler { changes.value += 1 }
        clock.advance(30)
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        for _ in 0 ..< 200 where storage.saveCount == saves {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(storage.saveCount, saves + 1)
        XCTAssertEqual(storage.grants.first?.lastUsedAt, clock.now)
        XCTAssertGreaterThanOrEqual(changes.value, 1)
    }

    func testFailedLastUsedSaveIsNotAnError() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = OAuthAuthority(
            storage: storage,
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            lastUsedSaveDelay: 3600
        )
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        storage.failsToSave = true
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        authority.flushLastUsed()
        // The grant keeps working and iMCP didn't lose its grants.
        XCTAssertNotNil(authority.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertEqual(storage.grants.count, 1)
    }

    // MARK: Saved clients

    func testRegisteredClientsSurviveARestart() async throws {
        let storage = InMemoryOAuthGrantStorage()
        let first = makeAuthority(storage: storage)
        let client = try first.register(name: "Claude", redirectURIs: [redirect, "http://127.0.0.1/cb"])
        XCTAssertEqual(storage.clients.map(\.id), [client.id])
        // The saved record holds only what the client asked for: no secret exists.
        XCTAssertEqual(storage.clients.first?.redirectURIs, [redirect, "http://127.0.0.1/cb"])

        let restarted = makeAuthority(storage: storage)
        let resolved = await restarted.resolveClient(id: client.id)
        XCTAssertEqual(resolved, client)
        // It can run a whole authorization, and an unknown ID still can't.
        let code = try issueCode(restarted, client: client)
        XCTAssertNoThrow(try exchange(restarted, code: code, client: client))
        let stranger = await restarted.resolveClient(id: OAuthAuthority.makeSecret(prefix: OAuthAuthority.clientPrefix))
        XCTAssertNil(stranger)
    }

    func testEvictingARegistrationUpdatesTheSavedClients() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = makeAuthority(storage: storage, clock: clock)
        var ids: [String] = []
        for _ in 0 ... OAuthAuthority.maximumRegisteredClients {
            ids.append(try register(authority).id)
            clock.advance(1)
        }
        XCTAssertEqual(storage.clients.count, OAuthAuthority.maximumRegisteredClients)
        XCTAssertFalse(storage.clients.contains { $0.id == ids[0] })
        XCTAssertTrue(storage.clients.contains { $0.id == ids.last })
    }

    func testRegistrationWorksWhenClientsCannotBeSaved() async throws {
        let storage = InMemoryOAuthGrantStorage()
        storage.failsToSaveClients = true
        let authority = makeAuthority(storage: storage)
        let client = try register(authority)
        let resolved = await authority.resolveClient(id: client.id)
        XCTAssertEqual(resolved, client)
        XCTAssertTrue(storage.clients.isEmpty)
    }

    func testUnreadableSavedClientsAreNotOverwritten() async throws {
        let storage = InMemoryOAuthGrantStorage()
        let old = try register(makeAuthority(storage: storage))

        storage.failsToLoadClients = true
        let authority = makeAuthority(storage: storage)
        let during = try register(authority)
        // Saving waits, so the earlier clients stay in storage.
        XCTAssertEqual(storage.clients.map(\.id), [old.id])

        storage.failsToLoadClients = false
        let after = try register(authority)
        XCTAssertEqual(Set(storage.clients.map(\.id)), [old.id, during.id, after.id])
        let resolved = await authority.resolveClient(id: old.id)
        XCTAssertNotNil(resolved)
    }

    func testPeerSnapshotsCarryClientsAndStayReadableByAnOlderMac() throws {
        let one = makeAuthority()
        let client = try register(one)
        let snapshot = one.peerSnapshot()
        XCTAssertEqual(snapshot.clients?.map(\.id), [client.id])

        // An older Mac decodes the same JSON without the new field.
        struct LegacySnapshot: Codable {
            var grants: [OAuthGrant]
            var tombstones: [UUID: Date]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let wire = try encoder.encode(snapshot)
        XCTAssertNoThrow(try JSONDecoder().decode(LegacySnapshot.self, from: wire))
        // A snapshot from an older Mac has no clients.
        let legacy = Data(#"{"grants":[],"tombstones":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(OAuthPeerSnapshot.self, from: legacy).clients)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try decoder.decode(OAuthPeerSnapshot.self, from: wire).clients?.map(\.id), [client.id])
    }

    func testMergingAPeerAddsItsValidClientsAndSavesThem() async throws {
        let storage = InMemoryOAuthGrantStorage()
        let two = makeAuthority(storage: storage)
        let good = OAuthClientRecord(
            id: OAuthAuthority.makeSecret(prefix: OAuthAuthority.clientPrefix),
            name: "Peer app",
            redirectURIs: [redirect],
            registeredAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        var wrongID = good
        wrongID = OAuthClientRecord(
            id: "https://evil.example/c.json",
            name: "x",
            redirectURIs: [redirect],
            registeredAt: good.registeredAt
        )
        let badRedirect = OAuthClientRecord(
            id: OAuthAuthority.makeSecret(prefix: OAuthAuthority.clientPrefix),
            name: "x",
            redirectURIs: ["http://evil.example/cb"],
            registeredAt: good.registeredAt
        )
        let none = OAuthClientRecord(
            id: OAuthAuthority.makeSecret(prefix: OAuthAuthority.clientPrefix),
            name: "x",
            redirectURIs: [],
            registeredAt: good.registeredAt
        )
        XCTAssertTrue(
            try two.mergePeerSnapshot(
                OAuthPeerSnapshot(grants: [], tombstones: [:], clients: [good, wrongID, badRedirect, none]),
                publicResources: []
            )
        )
        let resolved = await two.resolveClient(id: good.id)
        XCTAssertEqual(resolved?.name, "Peer app")
        XCTAssertEqual(storage.clients.map(\.id), [good.id])
        let rejected = await two.resolveClient(id: badRedirect.id)
        XCTAssertNil(rejected)
        // Merging it again changes nothing.
        XCTAssertFalse(
            try two.mergePeerSnapshot(
                OAuthPeerSnapshot(grants: [], tombstones: [:], clients: [good]),
                publicResources: []
            )
        )
    }

    // MARK: Refresh grace and expiry

    private func refreshRequest(_ authority: OAuthAuthority, _ token: String, client: OAuthClient) throws
        -> OAuthTokens
    {
        try authority.refresh(refreshToken: token, clientID: client.id, resource: nil, host: host)
    }

    func testAPreviousRefreshTokenWorksOnceShortlyAfterRotation() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = makeAuthority(storage: storage, clock: clock)
        let client = try register(authority)
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let second = try refreshRequest(authority, first.refreshToken, client: client)

        // The response with `second` never arrived, so the client presents `first` again.
        clock.advance(20)
        let third = try refreshRequest(authority, first.refreshToken, client: client)
        XCTAssertNotNil(authority.authenticate(accessToken: third.accessToken, resource: resource))
        XCTAssertNotEqual(third.refreshToken, second.refreshToken)
        // Rotation stays: only hashes are saved, and the chain keeps every token.
        let saved = String(decoding: try JSONEncoder().encode(storage.grants), as: UTF8.self)
        for token in [first.refreshToken, second.refreshToken, third.refreshToken] {
            XCTAssertFalse(saved.contains(token))
        }
        XCTAssertEqual(storage.grants.first?.retiredRefreshHashes.count, 2)

        // The grace works once: both earlier tokens now end the grant.
        XCTAssertThrowsError(try refreshRequest(authority, second.refreshToken, client: client))
        XCTAssertTrue(storage.grants.isEmpty)
        XCTAssertNil(authority.authenticate(accessToken: third.accessToken, resource: resource))
        XCTAssertThrowsError(try refreshRequest(authority, third.refreshToken, client: client))
    }

    func testAfterAGraceRefreshTheNewTokenKeepsWorkingAndTheOldOnesStayRetired() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = makeAuthority(storage: storage, clock: clock)
        let client = try register(authority)
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        _ = try refreshRequest(authority, first.refreshToken, client: client)
        clock.advance(5)
        let third = try refreshRequest(authority, first.refreshToken, client: client)
        // A normal refresh restores the grace for the token it replaces.
        clock.advance(5)
        let fourth = try refreshRequest(authority, third.refreshToken, client: client)
        XCTAssertNotNil(authority.authenticate(accessToken: fourth.accessToken, resource: resource))
        XCTAssertNil(storage.grants.first?.graceRotatedAt)
        // `first` is two rotations back, so it is reuse, not a lost response.
        XCTAssertThrowsError(try refreshRequest(authority, first.refreshToken, client: client))
        XCTAssertTrue(storage.grants.isEmpty)
    }

    func testThePreviousRefreshTokenEndsTheGrantOnceTheGraceWindowPasses() throws {
        let storage = InMemoryOAuthGrantStorage()
        let clock = Clock()
        let authority = makeAuthority(storage: storage, clock: clock)
        let client = try register(authority)
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        _ = try refreshRequest(authority, first.refreshToken, client: client)
        clock.advance(OAuthAuthority.refreshGraceWindow + 1)
        XCTAssertThrowsError(try refreshRequest(authority, first.refreshToken, client: client)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_grant")
        }
        XCTAssertTrue(storage.grants.isEmpty)
    }

    func testAnotherClientCannotUseTheGraceWindow() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)
        let other = try authority.register(name: "Other", redirectURIs: [redirect])
        let first = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        _ = try refreshRequest(authority, first.refreshToken, client: client)
        XCTAssertThrowsError(try refreshRequest(authority, first.refreshToken, client: other))
        XCTAssertEqual(authority.allGrants.count, 1)
    }

    func testRefreshTokensExpireWhenUnusedAndOnlyWhenALifetimeIsSet() throws {
        let lifetime: TimeInterval = 3600
        let clock = Clock()
        let storage = InMemoryOAuthGrantStorage()
        let limited = OAuthAuthority(
            storage: storage,
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            refreshLifetime: lifetime
        )
        let client = try register(limited)
        var tokens = try exchange(limited, code: try issueCode(limited, client: client), client: client)
        // Using the grant keeps it alive: the lifetime counts from the last refresh.
        for _ in 0 ..< 3 {
            clock.advance(lifetime - 10)
            tokens = try refreshRequest(limited, tokens.refreshToken, client: client)
        }
        clock.advance(lifetime + 1)
        XCTAssertThrowsError(try refreshRequest(limited, tokens.refreshToken, client: client)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_grant")
        }
        // An expired grant is gone, and its access tokens too.
        XCTAssertTrue(storage.grants.isEmpty)
        XCTAssertNil(limited.authenticate(accessToken: tokens.accessToken, resource: resource))

        // With no lifetime, an unused grant never expires.
        let unlimited = OAuthAuthority(
            storage: InMemoryOAuthGrantStorage(),
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            refreshLifetime: nil
        )
        let other = try register(unlimited)
        let kept = try exchange(unlimited, code: try issueCode(unlimited, client: other), client: other)
        clock.advance(400 * 24 * 3600)
        XCTAssertNoThrow(try refreshRequest(unlimited, kept.refreshToken, client: other))
    }

    func testRefreshExpiryCountsFromTheGrantWhenItNeverRotated() throws {
        let clock = Clock()
        let authority = OAuthAuthority(
            storage: InMemoryOAuthGrantStorage(),
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now },
            refreshLifetime: 100
        )
        let client = try register(authority)
        let tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        clock.advance(101)
        XCTAssertThrowsError(try refreshRequest(authority, tokens.refreshToken, client: client))
    }

    // MARK: CORS

    func testCrossOriginPathsAnswerPreflightWithoutCredentials() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        func preflight(_ path: String, method: String?, origin: String? = "https://app.example") -> HTTPRequestMessage {
            var headers = ["Access-Control-Request-Headers": "content-type, authorization"]
            if let origin { headers["Origin"] = origin }
            if let method { headers["Access-Control-Request-Method"] = method }
            return HTTPRequestMessage(method: "OPTIONS", path: path, headers: headers, body: Data(), keepAlive: false)
        }

        for (path, method) in [
            ("/register", "POST"), ("/token", "POST"),
            ("/.well-known/oauth-authorization-server", "GET"), ("/.well-known/oauth-protected-resource", "GET"),
            ("/.well-known/oauth-protected-resource/mcp", "GET"),
        ] {
            let response = await endpoints.handle(preflight(path, method: method), host: host)
            XCTAssertEqual(response.statusCode, 200, path)
            XCTAssertEqual(header(response, "Access-Control-Allow-Origin"), "*", path)
            XCTAssertEqual(header(response, "Access-Control-Allow-Methods"), "\(method), OPTIONS", path)
            XCTAssertEqual(header(response, "Access-Control-Allow-Headers"), "Content-Type, MCP-Protocol-Version", path)
            // No credentials, and no Authorization header, even though the page asked for it.
            XCTAssertNil(header(response, "Access-Control-Allow-Credentials"), path)
            XCTAssertFalse(try XCTUnwrap(header(response, "Access-Control-Allow-Headers")).contains("Authorization"))
            XCTAssertTrue(try rawBody(response).isEmpty)
        }
        // Another method than the path's one isn't allowed, so the browser blocks the call.
        for (path, method) in [
            ("/register", "GET"), ("/token", "DELETE"), ("/.well-known/oauth-authorization-server", "POST"),
        ] {
            let response = await endpoints.handle(preflight(path, method: method), host: host)
            XCTAssertEqual(response.statusCode, 405, path)
            XCTAssertNil(header(response, "Access-Control-Allow-Origin"), path)
        }
        // /authorize is a page the owner's browser opens, never a cross-site call. An OPTIONS that isn't a preflight
        // gets the plain 405.
        for message in [
            preflight("/authorize", method: "GET"), preflight("/token", method: nil),
            preflight("/token", method: "POST", origin: nil),
        ] {
            let response = await endpoints.handle(message, host: host)
            XCTAssertEqual(response.statusCode, 405, message.path)
            XCTAssertNil(header(response, "Access-Control-Allow-Origin"), message.path)
        }
    }

    func testCrossOriginResponsesNameTheOriginOnlyOnTheAllowedPaths() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(10))
        let origin = ["Origin": "https://app.example"]
        func withOrigin(_ message: HTTPRequestMessage) -> HTTPRequestMessage {
            var copy = message
            copy.headers.merge(origin) { $1 }
            return copy
        }

        let discovery = await endpoints.handle(
            withOrigin(get("/.well-known/oauth-authorization-server")),
            host: host
        )
        XCTAssertEqual(discovery.statusCode, 200)
        XCTAssertEqual(header(discovery, "Access-Control-Allow-Origin"), "*")
        XCTAssertNil(header(discovery, "Access-Control-Allow-Credentials"))
        // A caller that sends no Origin gets no CORS headers.
        let plain = await endpoints.handle(get("/.well-known/oauth-authorization-server"), host: host)
        XCTAssertNil(header(plain, "Access-Control-Allow-Origin"))

        let registration = await endpoints.handle(
            withOrigin(post("/register", json: ["redirect_uris": [redirect]])),
            host: host
        )
        XCTAssertEqual(registration.statusCode, 201)
        XCTAssertEqual(header(registration, "Access-Control-Allow-Origin"), "*")
        // Errors carry it too, so that the page can read them.
        let failedToken = await endpoints.handle(
            withOrigin(post("/token", form: ["grant_type": "refresh_token", "client_id": "x", "refresh_token": "y"])),
            host: host
        )
        XCTAssertEqual(failedToken.statusCode, 400)
        XCTAssertEqual(header(failedToken, "Access-Control-Allow-Origin"), "*")

        let authorize = await endpoints.handle(withOrigin(get("/authorize", query: "client_id=x")), host: host)
        XCTAssertNil(header(authorize, "Access-Control-Allow-Origin"))
    }

    // MARK: Helpers

    // MARK: Scopes

    func testDiscoveryListsTheScopes() {
        let expected = ["mcp", "mcp:read", "mcp:write"]
        XCTAssertEqual(
            OAuthEndpoints.authorizationServerMetadata(host: host)["scopes_supported"] as? [String],
            expected
        )
        XCTAssertEqual(OAuthEndpoints.protectedResourceMetadata(host: host)["scopes_supported"] as? [String], expected)
    }

    func testScopeParsing() throws {
        XCTAssertEqual(try OAuthScope.parse(nil), ["mcp"])
        XCTAssertEqual(try OAuthScope.parse(""), ["mcp"])
        XCTAssertEqual(try OAuthScope.parse("  "), ["mcp"])
        XCTAssertEqual(try OAuthScope.parse("mcp:read"), ["mcp:read"])
        XCTAssertEqual(try OAuthScope.parse("mcp:write mcp:read mcp:read"), ["mcp:read", "mcp:write"])
        XCTAssertEqual(OAuthScope.normalized(["mcp:write", "mcp"]), "mcp mcp:write")
        for bad in ["admin", "mcp:read admin", "MCP", "mcp:delete"] {
            XCTAssertThrowsError(try OAuthScope.parse(bad), bad) { error in
                XCTAssertEqual((error as? OAuthError)?.code, "invalid_scope")
            }
        }
    }

    func testApprovalRequestModelFollowsTheRequestedScope() throws {
        let authority = makeAuthority()
        func request(_ scope: String, redirect: String = "https://agent.example.com/callback") throws
            -> OAuthApprovalRequest
        {
            let client = try authority.register(name: "Agent", redirectURIs: [redirect])
            return try XCTUnwrap(
                authority.beginPending(
                    client: client,
                    redirectURI: client.redirectURIs[0],
                    state: nil,
                    challenge: challenge,
                    resource: resource,
                    scope: scope
                )
            )
        }
        // An unknown app that sends only `mcp` starts on read-only, and full access is allowed.
        let bare = try request("mcp")
        XCTAssertNil(bare.knownApp)
        XCTAssertTrue(bare.defaultReadOnly)
        XCTAssertTrue(bare.canGrantFullAccess)
        XCTAssertFalse(bare.requestsReadOnlyOnly)
        // Even asking for mcp:write starts the choice on read-only; the owner turns on changes.
        let write = try request("mcp mcp:write")
        XCTAssertTrue(write.defaultReadOnly)
        XCTAssertTrue(write.canGrantFullAccess)
        // Asking for mcp:read offers read-only only.
        let read = try request("mcp:read")
        XCTAssertTrue(read.defaultReadOnly)
        XCTAssertFalse(read.canGrantFullAccess)
        XCTAssertTrue(read.requestsReadOnlyOnly)
        // Asking for both is a full request.
        let both = try request("mcp:read mcp:write")
        XCTAssertFalse(both.requestsReadOnlyOnly)
        XCTAssertTrue(both.canGrantFullAccess)
        // A claude.ai redirect proves nothing, so it doesn't start the choice on full access either.
        let claude = try request("mcp", redirect: redirect)
        XCTAssertNotNil(claude.knownApp)
        XCTAssertTrue(claude.defaultReadOnly)
        XCTAssertTrue(claude.canGrantFullAccess)
        // A well-known app that asks for read-only still gets only that.
        let claudeRead = try request("mcp:read", redirect: redirect)
        XCTAssertTrue(claudeRead.defaultReadOnly)
        XCTAssertFalse(claudeRead.canGrantFullAccess)
    }

    func testTheOwnerCanChangeAGrantsAccessAndItsTokensFollow() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let client = try register(authority)
        var tokens = try exchange(
            authority,
            code: try issueCode(authority, client: client, readOnly: true),
            client: client
        )
        let id = try XCTUnwrap(authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.id)
        XCTAssertEqual(authority.grant(id: id)?.permissions, .readOnly)

        // Widening applies to the access token already issued, and refresh reports the full scope.
        clock.advance(1)
        try authority.setReadOnly(false, id: id)
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .allTools
        )
        tokens = try authority.refresh(
            refreshToken: tokens.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host,
            scope: "mcp"
        )
        XCTAssertEqual(tokens.scope, "mcp mcp:write")

        // Narrowing doesn't sign the app out: a refresh that asks for `mcp` gets a read-only token.
        clock.advance(1)
        try authority.setReadOnly(true, id: id)
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .readOnly
        )
        tokens = try authority.refresh(
            refreshToken: tokens.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host,
            scope: "mcp"
        )
        XCTAssertEqual(tokens.scope, "mcp:read")
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .readOnly
        )
    }

    func testAuthorizeAcceptsEachScopeAndRefusesUnknownOnes() async throws {
        let authority = makeAuthority()
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(200))
        let asked = LockedBox<[OAuthApprovalRequest]>([])
        endpoints.setApprovalHandler { request in
            asked.value.append(request)
            return .denied
        }
        func authorize(_ scope: String?) async throws -> ServedResponse {
            let client = try register(authority)
            var query =
                "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
                + "&code_challenge=\(challenge)&code_challenge_method=S256&resource=\(OAuthEndpoints.formEncode(resource))"
            if let scope { query += "&scope=\(OAuthEndpoints.formEncode(scope))" }
            return await endpoints.handle(get("/authorize", query: query), host: host)
        }
        let cases: [(String?, String)] = [
            (nil, "mcp"), ("mcp", "mcp"), ("mcp:read", "mcp:read"), ("mcp:write", "mcp:write"),
            ("mcp:write mcp:read", "mcp:read mcp:write"),
        ]
        for (scope, normalized) in cases {
            let response = try await authorize(scope)
            XCTAssertEqual(response.statusCode, 200, scope ?? "none")
            for _ in 0 ..< 100 where asked.value.last?.requestedScope != normalized {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(asked.value.last?.requestedScope, normalized, scope ?? "none")
        }
        let count = asked.value.count
        let unknown = try await authorize("mcp:read admin")
        XCTAssertEqual(unknown.statusCode, 400)
        XCTAssertTrue(String(decoding: try rawBody(unknown), as: UTF8.self).contains("isn&#39;t supported"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(asked.value.count, count, "A refused scope never asks the owner")
    }

    func testAnUnknownScopeRedirectsInvalidScopeForAnApprovedApp() async throws {
        let authority = makeAuthority()
        let client = try register(authority)
        _ = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(200))
        let query =
            "response_type=code&client_id=\(client.id)&redirect_uri=\(OAuthEndpoints.formEncode(redirect))"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&scope=bogus&resource=\(OAuthEndpoints.formEncode(resource))"
        let response = await endpoints.handle(get("/authorize", query: query), host: host)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertTrue(try XCTUnwrap(header(response, "Location")).contains("error=invalid_scope"))
    }

    func testTokenResponseReportsTheGrantedScope() async throws {
        for (requested, readOnly, expected) in [
            ("mcp:read", true, "mcp:read"), ("mcp", false, "mcp mcp:write"), ("mcp:write", false, "mcp mcp:write"),
            ("mcp", true, "mcp:read"),
        ] {
            let authority = makeAuthority()
            let client = try register(authority)
            let tokens = try exchange(
                authority,
                code: try issueCode(authority, client: client, readOnly: readOnly, scope: requested),
                client: client
            )
            XCTAssertEqual(tokens.scope, expected, requested)
            XCTAssertEqual(authority.allGrants.first?.scope, expected)
        }
        // A read-only request approved as full access is held to read-only.
        let authority = makeAuthority()
        let client = try register(authority)
        let tokens = try exchange(
            authority,
            code: try issueCode(authority, client: client, readOnly: false, scope: "mcp:read"),
            client: client
        )
        XCTAssertEqual(tokens.scope, "mcp:read")
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .readOnly
        )

        // The endpoint's JSON carries the same string.
        let endpoints = OAuthEndpoints(authority: authority, pollWindow: .milliseconds(200))
        let code = try issueCode(authority, client: client, readOnly: true, scope: "mcp:read")
        let response = await endpoints.handle(
            post(
                "/token",
                form: [
                    "grant_type": "authorization_code", "code": code, "client_id": client.id,
                    "redirect_uri": client.redirectURIs[0], "code_verifier": verifier, "resource": resource,
                ]
            ),
            host: host
        )
        XCTAssertEqual(try body(response)["scope"] as? String, "mcp:read")
    }

    func testRefreshKeepsTheGrantedScopeAndMayNarrowButNotWiden() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        func refresh(_ token: String, scope: String?) throws -> OAuthTokens {
            try authority.refresh(refreshToken: token, clientID: client.id, resource: nil, host: host, scope: scope)
        }

        // A full grant keeps its scope, or the same scope again, or any subset that still means full.
        var tokens = try exchange(
            authority,
            code: try issueCode(authority, client: client, readOnly: false),
            client: client
        )
        XCTAssertEqual(tokens.scope, "mcp mcp:write")
        tokens = try refresh(tokens.refreshToken, scope: nil)
        XCTAssertEqual(tokens.scope, "mcp mcp:write")
        tokens = try refresh(tokens.refreshToken, scope: "mcp:write")
        XCTAssertEqual(tokens.scope, "mcp mcp:write")
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .allTools
        )
        // An unknown scope is refused, and the refresh token still works afterward.
        XCTAssertThrowsError(try refresh(tokens.refreshToken, scope: "admin")) { error in
            XCTAssertEqual((error as? OAuthError)?.code, "invalid_scope")
        }
        // Narrowing to mcp:read gives a read-only grant from then on.
        tokens = try refresh(tokens.refreshToken, scope: "mcp:read")
        XCTAssertEqual(tokens.scope, "mcp:read")
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .readOnly
        )
        // It can't widen again, whichever broader scope it asks for, and the refusal doesn't rotate the token.
        for broader in ["mcp", "mcp:write", "mcp:read mcp:write"] {
            XCTAssertThrowsError(try refresh(tokens.refreshToken, scope: broader), broader) { error in
                XCTAssertEqual((error as? OAuthError)?.code, "invalid_scope")
            }
        }
        tokens = try refresh(tokens.refreshToken, scope: nil)
        XCTAssertEqual(tokens.scope, "mcp:read")
        tokens = try refresh(tokens.refreshToken, scope: "mcp:read")
        XCTAssertEqual(tokens.scope, "mcp:read")
        XCTAssertEqual(
            authority.authenticate(accessToken: tokens.accessToken, resource: resource)?.permissions,
            .readOnly
        )
    }

    func testAGrantSavedWithoutAScopeBehavesAsBefore() throws {
        let storage = InMemoryOAuthGrantStorage()
        let first = makeAuthority(storage: storage)
        let client = try register(first)
        let tokens = try exchange(first, code: try issueCode(first, client: client, readOnly: true), client: client)
        storage.grants[0].scope = nil

        let restarted = makeAuthority(storage: storage)
        func refresh(_ token: String, scope: String?) throws -> OAuthTokens {
            try restarted.refresh(refreshToken: token, clientID: client.id, resource: nil, host: host, scope: scope)
        }
        // The response says "mcp", as it always did, and the permissions stand.
        var next = try refresh(tokens.refreshToken, scope: nil)
        XCTAssertEqual(next.scope, "mcp")
        XCTAssertEqual(
            restarted.authenticate(accessToken: next.accessToken, resource: resource)?.permissions,
            .readOnly
        )
        // A read-only grant without a scope still can't be widened.
        XCTAssertThrowsError(try refresh(next.refreshToken, scope: "mcp:write")) { error in
            XCTAssertEqual((error as? OAuthError)?.code, "invalid_scope")
        }
        next = try refresh(next.refreshToken, scope: "mcp:read")
        XCTAssertEqual(next.scope, "mcp:read")
    }

    private func get(_ path: String, query: String = "", cookie: String? = nil) -> HTTPRequestMessage {
        HTTPRequestMessage(
            method: "GET",
            path: path,
            query: query,
            headers: cookie.map { ["Cookie": $0] } ?? [:],
            body: Data(),
            keepAlive: true
        )
    }

    private func post(_ path: String, form: [String: String]) -> HTTPRequestMessage {
        let body = form.map { "\($0.key)=\(OAuthEndpoints.formEncode($0.value))" }.joined(separator: "&")
        return HTTPRequestMessage(
            method: "POST",
            path: path,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data(body.utf8),
            keepAlive: true
        )
    }

    private func post(_ path: String, json: [String: Any]) -> HTTPRequestMessage {
        HTTPRequestMessage(
            method: "POST",
            path: path,
            headers: ["Content-Type": "application/json"],
            body: (try? JSONSerialization.data(withJSONObject: json)) ?? Data(),
            keepAlive: true
        )
    }

    private func header(_ response: ServedResponse, _ name: String) -> String? {
        guard case .raw(_, let headers, _) = response else { return nil }
        return headers[name]
    }

    private func rawBody(_ response: ServedResponse) throws -> Data {
        guard case .raw(_, _, let body) = response else {
            XCTFail("Expected raw HTTP response")
            throw NSError(domain: "OAuthTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Not a raw response"])
        }
        return body
    }

    private func body(_ response: ServedResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: rawBody(response)) as? [String: Any])
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: Typed codes, honest prompts, flooding and idle expiry (audit H3)

extension OAuthTests {
    private func standardAuthority(
        storage: InMemoryOAuthGrantStorage = InMemoryOAuthGrantStorage(),
        clock: Clock
    ) -> OAuthAuthority {
        OAuthAuthority(storage: storage, fetchMetadata: { _ in throw URLError(.cannotFindHost) }, now: { clock.now })
    }

    /// Starts a request and returns it with its poll secret.
    private func waitingRequest(_ authority: OAuthAuthority, client: OAuthClient) throws -> (
        OAuthApprovalRequest, String?
    ) {
        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: client.redirectURIs[0],
                state: "s",
                challenge: challenge,
                resource: resource
            )
        )
        return (request, authority.takePollSecret(forPending: request.id))
    }

    private func wrongCode(for request: OAuthApprovalRequest) -> String {
        request.verificationCode == "000000" ? "111111" : "000000"
    }

    func testAnApprovalWithAWrongOrMissingCodeIsADenial() throws {
        let authority = makeAuthority()
        for code in ["", "12345", "abcdef"] {
            let (request, secret) = try waitingRequest(authority, client: try register(authority))
            authority.setDecision(.approved(readOnly: false, code: code), for: request.id)
            guard case .denied = authority.outcome(ofPending: request.id, pollSecret: secret) else {
                return XCTFail("A code of \"\(code)\" approved")
            }
        }
        let (request, secret) = try waitingRequest(authority, client: try register(authority))
        authority.setDecision(.approved(readOnly: false, code: wrongCode(for: request)), for: request.id)
        guard case .denied = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            return XCTFail("A wrong code approved")
        }
    }

    func testTheRightCodeApprovesAndSpacesDoNotMatter() throws {
        let authority = makeAuthority()
        let client = try register(authority)
        let (request, secret) = try waitingRequest(authority, client: client)
        let grouped = ConfirmationCode.grouped(request.verificationCode)
        XCTAssertEqual(authority.checkVerificationCode(grouped, forPending: request.id), .accepted)
        authority.setDecision(.approved(readOnly: false, code: grouped), for: request.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            return XCTFail("The right code didn't approve")
        }
        XCTAssertNoThrow(try exchange(authority, code: code, client: client))
    }

    func testWrongCodesAreLimitedAndTheLastOneDenies() throws {
        let authority = makeAuthority()
        let (request, secret) = try waitingRequest(authority, client: try register(authority))
        let wrong = wrongCode(for: request)
        for left in stride(from: OAuthAuthority.maximumCodeAttempts - 1, through: 1, by: -1) {
            XCTAssertEqual(
                authority.checkVerificationCode(wrong, forPending: request.id),
                .rejected(attemptsLeft: left)
            )
        }
        XCTAssertEqual(authority.checkVerificationCode(wrong, forPending: request.id), .exhausted)
        // The request is over: even the right code can't bring it back.
        XCTAssertEqual(authority.checkVerificationCode(request.verificationCode, forPending: request.id), .exhausted)
        authority.setDecision(.approved(readOnly: true, code: request.verificationCode), for: request.id)
        guard case .denied = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            return XCTFail("A request that ran out of tries was approved")
        }
    }

    func testAClaudeRedirectNeitherRenamesTheAppNorHidesTheWarning() throws {
        let authority = makeAuthority()
        // Anyone can register a client that names claude.ai as its redirect.
        let client = try authority.register(name: "Totally Claude", redirectURIs: [redirect])
        let (request, _) = try waitingRequest(authority, client: client)
        XCTAssertEqual(request.clientName, "Totally Claude")
        XCTAssertTrue(request.isNewSelfRegisteredApp)
        XCTAssertTrue(request.warnings.contains(OAuthApprovalRequest.newSelfRegisteredAppWarning))
        XCTAssertEqual(request.displayedRedirect, redirect)
        XCTAssertFalse(request.confirmationPrompt.contains(request.verificationCode))
    }

    func testRequestsWithoutASenderShareASmallBudgetThatKnownSendersDoNotUse() throws {
        let clock = Clock()
        let authority = standardAuthority(clock: clock)
        let limits = OAuthFloodLimits.standard
        var started: [OAuthApprovalRequest] = []
        for _ in 0 ..< limits.anonymousPending + 3 {
            if case .started(let request, _) = pendingRequest(authority, try register(authority)) {
                started.append(request)
            }
        }
        XCTAssertEqual(started.count, limits.anonymousPending)
        // A known sender still gets a prompt.
        guard case .started = pendingRequest(authority, try register(authority), remote: "v4:owner") else {
            return XCTFail("A known sender should still be asked")
        }
        // Answering frees the waiting slots, but the per-minute budget still holds anonymous prompts back.
        for request in started { authority.setDecision(.denied, for: request.id) }
        var more = 0
        for _ in 0 ..< limits.anonymousPromptsPerMinute {
            if case .started = pendingRequest(authority, try register(authority)) { more += 1 }
        }
        XCTAssertEqual(more, limits.anonymousPromptsPerMinute - limits.anonymousPending)
        clock.advance(61)
        guard case .started = pendingRequest(authority, try register(authority)) else {
            return XCTFail("A new minute should allow another prompt")
        }
    }

    func testRegistrationNeverEvictsAnAppThatIsWaitingOrJustRegistered() async throws {
        let clock = Clock()
        let authority = standardAuthority(clock: clock)
        let waiting = try register(authority)
        guard case .started = pendingRequest(authority, waiting, remote: "v4:owner") else {
            return XCTFail("Expected a started request")
        }
        clock.advance(OAuthFloodLimits.standard.registrationProtection + 1)
        let early = try register(authority)
        clock.advance(1)
        for _ in 2 ..< OAuthAuthority.maximumRegisteredClients { _ = try register(authority) }
        // Every other client registered moments ago. A new one still gets in, by evicting the oldest of them,
        // so a flood can't lock out registration; the waiting app stays.
        clock.advance(1)
        let newest = try register(authority)
        let waitingStays = await authority.resolveClient(id: waiting.id)
        XCTAssertEqual(waitingStays?.id, waiting.id)
        let earlyGone = await authority.resolveClient(id: early.id)
        XCTAssertNil(earlyGone)
        // Once some are older than the protection time, those go first, and the newest stays.
        guard case .started = pendingRequest(authority, waiting, remote: "v4:owner") else {
            return XCTFail("Expected a started request")
        }
        clock.advance(OAuthFloodLimits.standard.registrationProtection + 1)
        _ = try register(authority)
        let newestStays = await authority.resolveClient(id: newest.id)
        XCTAssertEqual(newestStays?.id, newest.id)
        let stillThere = await authority.resolveClient(id: waiting.id)
        XCTAssertEqual(stillThere?.id, waiting.id)
    }

    func testNoisySendersCannotLockAnotherSenderOutOfRegistration() {
        let authority = standardAuthority(clock: Clock())
        var wait: Int?
        for noisy in ["v4:noisy-1", "v4:noisy-2", "v4:noisy-3"] {
            for _ in 0 ..< 25 { wait = authority.admitRegistration(remote: noisy) }
            XCTAssertNotNil(wait, noisy)
        }
        XCTAssertNil(authority.admitRegistration(remote: "v4:owner"))
        XCTAssertNil(authority.admitRegistration())
    }

    func testRefreshTokensStopWorkingAfterNinetyIdleDays() throws {
        let clock = Clock()
        let authority = standardAuthority(clock: clock)
        let client = try register(authority)
        var tokens = try exchange(authority, code: try issueCode(authority, client: client), client: client)
        // Each refresh starts the idle time again.
        clock.advance(OAuthAuthority.refreshIdleLifetime - 60)
        tokens = try refreshRequest(authority, tokens.refreshToken, client: client)
        clock.advance(OAuthAuthority.refreshIdleLifetime - 60)
        tokens = try refreshRequest(authority, tokens.refreshToken, client: client)
        clock.advance(OAuthAuthority.refreshIdleLifetime + 1)
        XCTAssertThrowsError(try refreshRequest(authority, tokens.refreshToken, client: client)) {
            XCTAssertEqual(($0 as? OAuthError)?.code, "invalid_grant")
        }
        XCTAssertTrue(authority.allGrants.isEmpty)
    }

    func testAGrantSavedBeforeIdleExpiryCountsAsUsedWhenItLoads() throws {
        let clock = Clock()
        let storage = InMemoryOAuthGrantStorage()
        let client = OAuthClient(
            id: OAuthAuthority.makeSecret(prefix: OAuthAuthority.clientPrefix),
            name: "Old",
            redirectURIs: [redirect]
        )
        let token = OAuthAuthority.makeSecret(prefix: OAuthAuthority.refreshPrefix)
        let longAgo = clock.now.addingTimeInterval(-2 * OAuthAuthority.refreshIdleLifetime)
        storage.grants = [
            OAuthGrant(
                id: UUID(),
                clientID: client.id,
                clientName: client.name,
                redirectHost: "claude.ai",
                resource: resource,
                permissions: .readOnly,
                createdAt: longAgo,
                refreshHash: OAuthAuthority.hash(token),
                rotatedAt: longAgo
            )
        ]
        let authority = standardAuthority(storage: storage, clock: clock)
        XCTAssertNoThrow(try refreshRequest(authority, token, client: client))
    }
}
