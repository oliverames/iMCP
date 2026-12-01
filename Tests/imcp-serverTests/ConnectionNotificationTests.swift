import Foundation
import XCTest

final class ConnectionNotificationTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func test_firstConnectionIsAnnouncedOnce() throws {
        var c = ConnectionNotificationCoalescer()
        XCTAssertTrue(c.connected(client: "a", mode: .firstConnection, now: t0))
        c.disconnected(client: "a", now: t0 + 1)
        XCTAssertFalse(c.connected(client: "a", mode: .firstConnection, now: t0 + 60))
        XCTAssertTrue(c.connected(client: "b", mode: .firstConnection, now: t0 + 60))
    }

    func test_quietWhileAnotherConnectionIsOpen() throws {
        var c = ConnectionNotificationCoalescer()
        XCTAssertTrue(c.connected(client: "a", mode: .firstConnection, now: t0))
        XCTAssertFalse(c.connected(client: "a", mode: .firstConnection, now: t0 + 3600))
    }

    func test_announcedAgainAfterMoreThanTenMinutesAway() throws {
        var c = ConnectionNotificationCoalescer()
        _ = c.connected(client: "a", mode: .firstConnection, now: t0)
        c.disconnected(client: "a", now: t0 + 10)
        XCTAssertFalse(c.connected(client: "a", mode: .firstConnection, now: t0 + 10 + 600))
        c.disconnected(client: "a", now: t0 + 700)
        XCTAssertTrue(c.connected(client: "a", mode: .firstConnection, now: t0 + 700 + 601))
    }

    func test_everyConnectionAndOff() throws {
        var c = ConnectionNotificationCoalescer()
        XCTAssertTrue(c.connected(client: "a", mode: .everyConnection, now: t0))
        XCTAssertTrue(c.connected(client: "a", mode: .everyConnection, now: t0 + 1))
        XCTAssertFalse(c.connected(client: "a", mode: .off, now: t0 + 2))
        // Off still records the client, so switching back does not announce it.
        XCTAssertFalse(c.connected(client: "a", mode: .firstConnection, now: t0 + 3))
    }

    func test_modeStoredInDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ConnectionNotificationTests-\(UUID())"))
        XCTAssertEqual(ConnectionNotificationMode.current(defaults), .firstConnection)
        defaults.set("off", forKey: ConnectionNotificationMode.defaultsKey)
        XCTAssertEqual(ConnectionNotificationMode.current(defaults), .off)
        defaults.set("bogus", forKey: ConnectionNotificationMode.defaultsKey)
        XCTAssertEqual(ConnectionNotificationMode.current(defaults), .firstConnection)
    }

    func test_signedLocalClient() throws {
        let content = ConnectionNotificationContent(
            .init(
                clientName: "com.anthropic.claude-code",
                publisher: "Anthropic PBC",
                isSigned: true,
                route: .thisMac,
                trust: .signature
            )
        )
        XCTAssertEqual(content.title, "Claude Code connected")
        XCTAssertEqual(content.body, "On this Mac, signed by Anthropic PBC.\nAlready trusted.")
        XCTAssertEqual(content.threadIdentifier, "client-connection-com.anthropic.claude-code")
    }

    func test_unsignedLocalCredentialClient() throws {
        let content = ConnectionNotificationContent(
            .init(
                clientName: "orchestrator-livecheck",
                publisher: nil,
                isSigned: false,
                route: .thisMac,
                trust: .credential
            )
        )
        XCTAssertEqual(content.title, "orchestrator-livecheck connected")
        XCTAssertEqual(content.body, "On this Mac, unsigned.\nTrusted by its iMCP credential.")
    }

    func test_remoteClients() throws {
        let tailnet = ConnectionNotificationContent(
            .init(
                clientName: "Work laptop",
                publisher: nil,
                isSigned: false,
                route: .tailnet(device: "MacBook Pro"),
                trust: .accessToken
            )
        )
        XCTAssertEqual(tailnet.body, "From “MacBook Pro” over your tailnet.\nUses an access token.")
        let web = ConnectionNotificationContent(
            .init(
                clientName: "ChatGPT",
                publisher: nil,
                isSigned: false,
                route: .internet,
                trust: .oauth
            )
        )
        XCTAssertEqual(web.title, "ChatGPT connected")
        XCTAssertEqual(web.body, "Over the internet.\nApproved through OAuth.")
    }
}
