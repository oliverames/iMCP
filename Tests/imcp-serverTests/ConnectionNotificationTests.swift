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
        XCTAssertEqual(content.body, "An app from Anthropic on this Mac.")
        XCTAssertEqual(content.threadIdentifier, "client-connection-com.anthropic.claude-code")
        XCTAssertEqual(content.clientKey, "com.anthropic.claude-code")
        XCTAssertEqual(content.userInfo[ConnectionNotificationContent.clientTitleInfoKey], "Claude Code")
    }

    func test_unsignedLocalClientLeavesAccessOutWhenUnknown() throws {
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
        XCTAssertEqual(content.body, "A script on this Mac.")
    }

    func test_remoteClients() throws {
        let tailnet = ConnectionNotificationContent(
            .init(
                clientName: "Work laptop",
                publisher: nil,
                isSigned: false,
                route: .tailnet(device: "MacBook Pro"),
                trust: .accessToken,
                access: .canChange
            )
        )
        XCTAssertEqual(tailnet.body, "From “MacBook Pro” over Tailscale. It can read and change your data.")
        let web = ConnectionNotificationContent(
            .init(
                clientName: "ChatGPT",
                publisher: nil,
                isSigned: false,
                route: .internet,
                trust: .oauth,
                access: .readOnly
            )
        )
        XCTAssertEqual(web.title, "ChatGPT connected")
        XCTAssertEqual(web.body, "Over the internet, approved with sign-in. Read only.")
        let token = ConnectionNotificationContent(
            .init(
                clientName: "Script",
                publisher: nil,
                isSigned: false,
                route: .internet,
                trust: .accessToken,
                access: .limited
            )
        )
        XCTAssertEqual(token.body, "Over the internet, with an access token. Limited to the tools you chose.")
    }

    func test_accessFromPermissions() throws {
        XCTAssertEqual(ConnectionNotificationInfo.Access(.readOnly), .readOnly)
        XCTAssertEqual(ConnectionNotificationInfo.Access(.allTools), .canChange)
        XCTAssertEqual(ConnectionNotificationInfo.Access(.custom(["a"])), .limited)
    }

    func test_shortPublisher() throws {
        XCTAssertEqual(ConnectionNotificationContent.shortPublisher("Anthropic PBC"), "Anthropic")
        XCTAssertEqual(ConnectionNotificationContent.shortPublisher("Acme, Inc."), "Acme")
        XCTAssertEqual(ConnectionNotificationContent.shortPublisher("Inc"), "Inc")
    }

    func test_actions() throws {
        XCTAssertEqual(
            ConnectionNotificationAction(actionIdentifier: ConnectionNotificationContent.muteActionIdentifier),
            .mute
        )
        XCTAssertEqual(
            ConnectionNotificationAction(actionIdentifier: ConnectionNotificationContent.settingsActionIdentifier),
            .showSettings
        )
        XCTAssertEqual(
            ConnectionNotificationAction(actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier"),
            .showSettings
        )
        XCTAssertEqual(
            ConnectionNotificationAction(actionIdentifier: "com.apple.UNNotificationDismissActionIdentifier"),
            .none
        )
        let category = ConnectionNotificationContent.category
        XCTAssertEqual(category.identifier, ConnectionNotificationContent.categoryIdentifier)
        XCTAssertEqual(
            category.actions.map(\.identifier),
            [
                ConnectionNotificationContent.muteActionIdentifier,
                ConnectionNotificationContent.settingsActionIdentifier,
            ]
        )
    }

    func test_mutedAppsPersistAndUndo() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ConnectionNotificationTests-\(UUID())"))
        var muted = MutedConnectionApps.load(defaults)
        XCTAssertFalse(muted.isMuted("b"))
        muted.mute("b", name: "Beta")
        muted.mute("a", name: "Alpha")
        muted.save(defaults)

        var reloaded = MutedConnectionApps.load(defaults)
        XCTAssertTrue(reloaded.isMuted("a"))
        XCTAssertEqual(reloaded.entries.map(\.name), ["Alpha", "Beta"])
        reloaded.unmute("a")
        reloaded.save(defaults)
        XCTAssertFalse(MutedConnectionApps.load(defaults).isMuted("a"))
        XCTAssertTrue(MutedConnectionApps.load(defaults).isMuted("b"))
    }
}
