import CryptoKit
import Foundation
import JSONSchema
import MCP
import Network
import XCTest

final class MobileActivityAndTransportTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - MobileActivityStore

    /// A phone on this version reads events from an older Mac, which sends no title,
    /// and names the tool from its identifier.
    func testActivityEventWithoutTitleDecodesAndGetsReadableName() throws {
        let json = Data(
            """
            {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","sequence":1,"timestamp":1796659200,
            "clientName":"Claude","serviceName":"Notes","toolName":"notes_apply_edit","isWrite":true,
            "outcome":"succeeded","durationMs":5}
            """.utf8
        )
        let event = try MobileCoding.decoder.decode(MobileActivityEvent.self, from: json)
        XCTAssertNil(event.toolTitle)
        XCTAssertEqual(event.displayTitle, "Notes Apply Edit")

        var titled = event
        titled.toolTitle = "Apply Edit"
        let roundTrip = try MobileCoding.decoder.decode(
            MobileActivityEvent.self,
            from: MobileCoding.encoder.encode(titled)
        )
        XCTAssertEqual(roundTrip.displayTitle, "Apply Edit")
    }

    func testActivityStoreRingBufferAndPersistence() async throws {
        let url = directory.appendingPathComponent("activity.json")
        let store = try MobileActivityStore(url: url, maxEvents: 3)

        for index in 1 ... 5 {
            await store.record(
                MobileActivityEvent(
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(index)),
                    clientName: "Claude",
                    serviceName: "Calendar",
                    toolName: "events_fetch_\(index)",
                    isWrite: index % 2 == 0,
                    outcome: .succeeded,
                    durationMs: index * 10
                )
            )
        }

        let events = await store.allEvents()
        XCTAssertEqual(events.map(\.toolName), ["events_fetch_3", "events_fetch_4", "events_fetch_5"])
        XCTAssertEqual(events.map(\.sequence), [3, 4, 5])

        let reloaded = try MobileActivityStore(url: url, maxEvents: 3)
        let reloadedEvents = await reloaded.allEvents()
        XCTAssertEqual(reloadedEvents, events)

        let next = await reloaded.record(
            MobileActivityEvent(
                clientName: "Cursor",
                serviceName: "Notes",
                toolName: "notes_create",
                isWrite: true,
                outcome: .denied,
                detail: "Writes disabled"
            )
        )
        XCTAssertEqual(next.sequence, 6)
    }

    func testActivityStorePerDeviceAcknowledgementAndReset() async throws {
        let url = directory.appendingPathComponent("activity.json")
        let store = try MobileActivityStore(url: url, maxEvents: 10)

        await store.record(
            MobileActivityEvent(
                clientName: "Claude",
                serviceName: "Contacts",
                toolName: "contacts_search",
                isWrite: false,
                outcome: .succeeded
            )
        )
        await store.record(
            MobileActivityEvent(
                clientName: "Claude",
                serviceName: "Messages",
                toolName: "messages_send",
                isWrite: true,
                outcome: .denied,
                detail: "Declined"
            )
        )

        let initialPending = await store.pendingEvents(for: "phone-1")
        XCTAssertEqual(initialPending.map(\.sequence), [1, 2])

        await store.acknowledge(1, for: "phone-1")
        let afterFirstAck = await store.pendingEvents(for: "phone-1")
        XCTAssertEqual(afterFirstAck.map(\.sequence), [2])

        let otherDevicePending = await store.pendingEvents(for: "phone-2")
        XCTAssertEqual(otherDevicePending.map(\.sequence), [1, 2])

        await store.acknowledge(2, for: "phone-1")
        let drained = await store.pendingEvents(for: "phone-1")
        XCTAssertTrue(drained.isEmpty)

        await store.resetAcknowledgement(for: "phone-1")
        let resetPending = await store.pendingEvents(for: "phone-1")
        XCTAssertEqual(resetPending.map(\.sequence), [1, 2])
    }

    func testMobileServiceSyncsActivityToConnectedPhone() async throws {
        let activityURL = directory.appendingPathComponent("activity.json")
        let activityStore = try MobileActivityStore(url: activityURL)
        let pairings = MobileMemoryPairings()
        let service = MobileService(
            cache: try MobileCache(
                url: directory.appendingPathComponent("cache.sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            activityStore: activityStore,
            pairings: pairings,
            reconnectGrace: .milliseconds(500),
            advertise: false,
            pollInterval: .seconds(60)
        )

        let syncedBatches = ActivityRecorder()
        let tools = [
            Tool(
                name: MobileActivityLink.syncTool,
                description: "Sync activity",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(readOnlyHint: false, openWorldHint: false)
            ) { input in
                let request = try MobileCoding.decoder.decode(
                    MobileActivitySyncRequest.self,
                    from: JSONEncoder().encode(input)
                )
                await syncedBatches.append(request.events)
                let maxSeq = request.events.map(\.sequence).max() ?? 0
                let response = MobileActivitySyncResponse(ackedSequence: maxSeq)
                return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(response))
            }
        ]

        let code = try await service.beginPairing()
        let listeningPort = await service.listeningPort
        let port = try XCTUnwrap(listeningPort)
        let session = try await MobileDialer.connect(
            to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!),
            with: MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"),
            timeout: .seconds(5)
        )
        let peerTask = Task { try await MobilePeer.serve(session.channel, tools: tools, version: "test") }
        defer {
            peerTask.cancel()
        }

        for _ in 0 ..< 100 where await !service.isConnected {
            try await Task.sleep(for: .milliseconds(25))
        }
        let connected = await service.isConnected
        XCTAssertTrue(connected)

        await service.recordActivity(
            MobileActivityEvent(
                clientName: "Claude Desktop",
                serviceName: "Notes",
                toolName: "notes_search",
                isWrite: false,
                outcome: .succeeded,
                durationMs: 24
            )
        )

        for _ in 0 ..< 100 where await syncedBatches.all.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }

        let received = await syncedBatches.all.flatMap { $0 }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.clientName, "Claude Desktop")
        XCTAssertEqual(received.first?.serviceName, "Notes")
        XCTAssertEqual(received.first?.toolName, "notes_search")
        XCTAssertEqual(received.first?.isWrite, false)
        XCTAssertEqual(received.first?.outcome, .succeeded)
        XCTAssertEqual(received.first?.durationMs, 24)
        let acked = await activityStore.ackedSequence(for: "phone-1")
        XCTAssertEqual(acked, 1)

        await service.stop()
        await session.channel.disconnect()
    }

    func testActivityPersistedBeforeARelaunchReachesThePhoneWithoutNewToolCalls() async throws {
        let activityURL = directory.appendingPathComponent("activity.json")
        let before = try MobileActivityStore(url: activityURL)
        await before.record(
            MobileActivityEvent(
                clientName: "Claude Desktop",
                serviceName: "Notes",
                toolName: "notes_search",
                isWrite: false,
                outcome: .succeeded,
                durationMs: 5
            )
        )
        // A relaunched Mac has no store in memory; it opens the one on disk.
        let pairings = MobileMemoryPairings()
        let service = MobileService(
            cache: try MobileCache(
                url: directory.appendingPathComponent("cache.sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            pairings: pairings,
            activityStoreOpener: { try MobileActivityStore(url: activityURL) },
            advertise: false,
            pollInterval: .seconds(60)
        )
        let link = RecordingActivityLink()
        try pairings.save(link.device, key: SymmetricKey(size: .bits256))
        await service.attach(link)
        for _ in 0 ..< 100 where link.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(link.sent.count, 1)
        await service.stop()
    }

    // MARK: - MobilePairingCode Multi-Transport

    func testPairingCodeRoundTripsMultiTransportEndpoints() throws {
        let secret = Data(repeating: 0xAB, count: 32)
        let code = MobilePairingCode(
            service: "iMCP on Mac",
            pairingID: "pair-123",
            secret: secret,
            tailnetHost: "mac-imcp.tailnet.ts.net",
            tailnetPort: 4628,
            funnelURL: "https://mac-imcp.tailnet.ts.net",
            cloudflareURL: "imcp.example.com"
        )

        XCTAssertEqual(code.tailnetHost, "mac-imcp.tailnet.ts.net")
        XCTAssertEqual(code.tailnetPort, 4628)
        XCTAssertEqual(code.funnelURL, "wss://mac-imcp.tailnet.ts.net/mobile")
        XCTAssertEqual(code.cloudflareURL, "wss://imcp.example.com/mobile")

        let decoded = try XCTUnwrap(MobilePairingCode(url: code.url))
        XCTAssertEqual(decoded, code)
    }

    func testPairingCodeRemainsCompatibleWithoutRemoteEndpoints() throws {
        let secret = Data(repeating: 0xCD, count: 32)
        let code = MobilePairingCode(service: "iMCP on Mac", pairingID: "pair-456", secret: secret)
        let decoded = try XCTUnwrap(MobilePairingCode(url: code.url))
        XCTAssertEqual(decoded, code)
        XCTAssertNil(decoded.tailnetHost)
        XCTAssertNil(decoded.tailnetPort)
        XCTAssertNil(decoded.funnelURL)
        XCTAssertNil(decoded.cloudflareURL)
    }

    // MARK: - MobileTransportMode Selection

    func testTransportModeCandidateSelection() {
        let allConfigured: (String, String?, UInt16?, String?, String?) = (
            "iMCP on Mac",
            "100.64.0.5",
            nil,
            "wss://mac.ts.net/mobile",
            "wss://tunnel.example.com/mobile"
        )

        XCTAssertEqual(
            MobileTransportMode.automatic.candidates(
                service: allConfigured.0,
                tailnetHost: allConfigured.1,
                tailnetPort: allConfigured.2,
                funnelURL: allConfigured.3,
                cloudflareURL: allConfigured.4
            ),
            [
                .bonjour(service: "iMCP on Mac"),
                .cloudflare(url: URL(string: "wss://tunnel.example.com/mobile")!),
                .tailscaleVPN(host: "100.64.0.5", port: MobileLink.defaultRemotePort),
                .tailscaleFunnel(url: URL(string: "wss://mac.ts.net/mobile")!),
            ]
        )

        XCTAssertEqual(
            MobileTransportMode.localOnly.candidates(
                service: allConfigured.0,
                tailnetHost: allConfigured.1,
                tailnetPort: allConfigured.2,
                funnelURL: allConfigured.3,
                cloudflareURL: allConfigured.4
            ),
            [.bonjour(service: "iMCP on Mac")]
        )

        XCTAssertEqual(
            MobileTransportMode.tailscaleVPN.candidates(
                service: "iMCP on Mac",
                tailnetHost: "mac.ts.net",
                tailnetPort: 4999,
                funnelURL: nil,
                cloudflareURL: nil
            ),
            [.tailscaleVPN(host: "mac.ts.net", port: 4999)]
        )

        XCTAssertTrue(
            MobileTransportMode.tailscaleVPN.candidates(
                service: "iMCP on Mac",
                tailnetHost: "   ",
                tailnetPort: nil,
                funnelURL: nil,
                cloudflareURL: nil
            ).isEmpty
        )

        XCTAssertEqual(
            MobileTransportMode.tailscaleFunnel.candidates(
                service: "iMCP on Mac",
                tailnetHost: nil,
                tailnetPort: nil,
                funnelURL: "https://mac.ts.net",
                cloudflareURL: nil
            ),
            [.tailscaleFunnel(url: URL(string: "wss://mac.ts.net/mobile")!)]
        )

        XCTAssertEqual(
            MobileTransportMode.cloudflare.candidates(
                service: "iMCP on Mac",
                tailnetHost: nil,
                tailnetPort: nil,
                funnelURL: nil,
                cloudflareURL: "wss://cf.example.com/mobile"
            ),
            [.cloudflare(url: URL(string: "wss://cf.example.com/mobile")!)]
        )
    }

    // MARK: - WebSocket + AEAD End-to-End

    func testWebSocketEncryptedChannelPairingAndReconnect() async throws {
        let pairings = MobileMemoryPairings()
        let service = MobileService(
            cache: try MobileCache(
                url: directory.appendingPathComponent("cache.sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            pairings: pairings,
            reconnectGrace: .milliseconds(500),
            advertise: false,
            pollInterval: .seconds(60)
        )

        let code = try await service.beginPairing()
        try await service.startWebSocketListener(port: 0)
        let maybeWSPort = await service.webSocketPort
        let wsPort = try XCTUnwrap(maybeWSPort)
        let wsURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(wsPort)/mobile"))
        let tools = [
            Tool(
                name: "alarms_list",
                description: "List alarms",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: true, openWorldHint: false)
            ) { _ in
                ["source": "live", "transport": "websocket"]
            }
        ]

        // 1. Pair over WebSocket + AEAD.
        let pairSession = try await MobileWebSocketDialer.connect(
            to: wsURL,
            with: MobileWebSocketDialer.pairing(code, device: "phone-ws", name: "WS iPhone"),
            timeout: .seconds(5)
        )
        let deviceKey = try XCTUnwrap(pairSession.deviceKey)
        let firstPeer = Task { try await MobilePeer.serve(pairSession.channel, tools: tools, version: "test") }
        for _ in 0 ..< 100 where await !service.isConnected {
            try await Task.sleep(for: .milliseconds(25))
        }
        let connectedTransport = await service.connectedTransport
        XCTAssertEqual(connectedTransport, .cloudflare)

        let liveResult = try await service.call("alarms_list", [:])
        XCTAssertEqual(liveResult.objectValue?["transport"], "websocket")

        firstPeer.cancel()
        await pairSession.channel.disconnect()
        for _ in 0 ..< 100 where await service.isConnected {
            try await Task.sleep(for: .milliseconds(25))
        }

        // 2. Reconnect with derived device key over WebSocket + AEAD.
        let reconnectSession = try await MobileWebSocketDialer.connect(
            to: wsURL,
            with: MobileWebSocketDialer.paired(device: "phone-ws", name: "WS iPhone", key: deviceKey),
            timeout: .seconds(5)
        )
        let secondPeer = Task { try await MobilePeer.serve(reconnectSession.channel, tools: tools, version: "test") }
        for _ in 0 ..< 100 where await !service.isConnected {
            try await Task.sleep(for: .milliseconds(25))
        }
        let secondResult = try await service.call("alarms_list", [:])
        XCTAssertEqual(secondResult.objectValue?["source"], "live")

        secondPeer.cancel()
        await reconnectSession.channel.disconnect()
        await service.stop()
    }

    /// A Siri tool call dials the Mac as an MCP client over the same WebSocket route
    /// (Cloudflare Tunnel, Tailscale Funnel) that the sync connection uses.
    func testAWebSocketClientRoleDialIsServedTheMacToolServerAndNeverBecomesTheLink() async throws {
        let service = MobileService(
            cache: try MobileCache(
                url: directory.appendingPathComponent("cache.sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            pairings: MobileMemoryPairings(),
            reconnectGrace: .milliseconds(500),
            advertise: false,
            pollInterval: .seconds(60)
        )
        let macRead = Tool(
            name: "mac_read",
            description: "read",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: true)
        ) { _ in "ok" }
        let served = ServedDevices()
        await service.setMacToolServerProvider { device in
            await served.note(device.name)
            return await MobilePeer.server([macRead], version: "test")
        }

        // Pair over the WebSocket, then let that connection go.
        let code = try await service.beginPairing()
        try await service.startWebSocketListener(port: 0)
        let maybeWSPort = await service.webSocketPort
        let wsPort = try XCTUnwrap(maybeWSPort)
        let wsURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(wsPort)/mobile"))
        let pairSession = try await MobileWebSocketDialer.connect(
            to: wsURL,
            with: MobileWebSocketDialer.pairing(code, device: "phone-ws", name: "WS iPhone"),
            timeout: .seconds(5)
        )
        let deviceKey = try XCTUnwrap(pairSession.deviceKey)
        await pairSession.channel.disconnect()

        // The phone dials again as an MCP client and gets the Mac's server for it.
        let clientSession = try await MobileWebSocketDialer.connect(
            to: wsURL,
            with: MobileWebSocketDialer.paired(
                device: "phone-ws",
                name: "WS iPhone",
                key: deviceKey,
                role: .client
            ),
            timeout: .seconds(5)
        )
        let client = MCP.Client(name: "iPhone", version: "test")
        try await client.connect(transport: clientSession.channel)
        let listed = try await client.listTools()
        XCTAssertEqual(listed.tools.map(\.name), ["mac_read"])
        let called = try await client.callTool(name: "mac_read", arguments: [:])
        XCTAssertEqual(called.isError, false)

        // A tool call is short-lived and must not replace the phone's sync link.
        let connected = await service.isConnected
        XCTAssertFalse(connected)
        let servedNames = await served.names
        XCTAssertEqual(servedNames, ["WS iPhone"])

        // Unpairing the phone ends its open tool connection.
        await service.unpair("phone-ws")
        let answered = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await client.callTool(name: "mac_read", arguments: [:])) != nil }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertFalse(answered, "An unpaired phone's tool connection kept working.")
        await client.disconnect()
        await service.stop()
    }

    func testEncryptedChannelRejectsTamperingAndReplay() async throws {
        let psk = SymmetricKey(size: .bits256)
        let phonePriv = Curve25519.KeyAgreement.PrivateKey()
        let macPriv = Curve25519.KeyAgreement.PrivateKey()
        let phonePub = phonePriv.publicKey.rawRepresentation
        let macPub = macPriv.publicKey.rawRepresentation

        let phoneKeys = try MobileKeyExchange.sessionKeys(
            privateKey: phonePriv,
            peer: macPub,
            psk: psk,
            device: "d1",
            phone: phonePub,
            mac: macPub,
            role: .phone
        )
        let macKeys = try MobileKeyExchange.sessionKeys(
            privateKey: macPriv,
            peer: phonePub,
            psk: psk,
            device: "d1",
            phone: phonePub,
            mac: macPub,
            role: .mac
        )

        // Capture a valid encrypted frame sent from phone -> mac.
        let phoneWire = InMemoryFrameWire()
        let phoneChannel = MobileEncryptedChannel(
            wire: phoneWire,
            sendKey: phoneKeys.send,
            receiveKey: phoneKeys.receive,
            role: .phone
        )
        try await phoneChannel.send(Data("hello-1".utf8))
        try await phoneChannel.send(Data("hello-2".utf8))
        let sentFrames = await phoneWire.sentFrames
        XCTAssertEqual(sentFrames.count, 2)

        // Valid order succeeds.
        let macWire1 = InMemoryFrameWire(incoming: sentFrames)
        let macChannel1 = MobileEncryptedChannel(
            wire: macWire1,
            sendKey: macKeys.send,
            receiveKey: macKeys.receive,
            role: .mac
        )
        try await macChannel1.connect()
        let stream1 = await macChannel1.receive()
        var received: [Data] = []
        do {
            for try await msg in stream1 {
                received.append(msg)
            }
        } catch {}
        XCTAssertEqual(received, [Data("hello-1".utf8), Data("hello-2".utf8)])

        // Replaying frame 0 twice is rejected and closes channel.
        let replayWire = InMemoryFrameWire(incoming: [sentFrames[0], sentFrames[0]])
        let replayChannel = MobileEncryptedChannel(
            wire: replayWire,
            sendKey: macKeys.send,
            receiveKey: macKeys.receive,
            role: .mac
        )
        try await replayChannel.connect()
        let replayStream = await replayChannel.receive()
        var replayReceived: [Data] = []
        do {
            for try await msg in replayStream {
                replayReceived.append(msg)
            }
        } catch {}
        XCTAssertEqual(replayReceived, [Data("hello-1".utf8)])
        let replayClosed = await replayChannel.isClosed
        XCTAssertTrue(replayClosed)

        // Tampering with ciphertext is rejected.
        var tampered = sentFrames[0]
        tampered[tampered.count - 1] ^= 0xFF
        let tamperWire = InMemoryFrameWire(incoming: [tampered])
        let tamperChannel = MobileEncryptedChannel(
            wire: tamperWire,
            sendKey: macKeys.send,
            receiveKey: macKeys.receive,
            role: .mac
        )
        try await tamperChannel.connect()
        let tamperStream = await tamperChannel.receive()
        var tamperReceived: [Data] = []
        do {
            for try await msg in tamperStream {
                tamperReceived.append(msg)
            }
        } catch {}
        XCTAssertTrue(tamperReceived.isEmpty)
        let tamperClosed = await tamperChannel.isClosed
        XCTAssertTrue(tamperClosed)
    }

    func testWebSocketHandshakeAcceptKeyMatchesRFC6455Vector() {
        // RFC 6455 Section 1.3 example vector
        let accept = MobileWebSocketHandshake.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        XCTAssertEqual(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        XCTAssertTrue(
            MobileWebSocketHandshake.isUpgradeRequest(
                method: "GET",
                headers: [
                    "Upgrade": "websocket",
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
                ]
            )
        )
        XCTAssertFalse(
            MobileWebSocketHandshake.isUpgradeRequest(
                method: "POST",
                headers: [
                    "Upgrade": "websocket",
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
                ]
            )
        )
    }

    func testDevBootstrapDefaultsAndCertSeedingRespectsExistingSettings() throws {
        let suiteName = "DevBootstrapTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let certURL = directory.appendingPathComponent("cloudflared/cert.pem")
        DevBootstrap.seedMacDefaultsAndCertIfNeeded(defaults: defaults, containerCertURL: certURL)

        if DevBootstrap.isConfigured {
            XCTAssertEqual(defaults.string(forKey: "cloudflareTunnelHostname"), DevBootstrap.cloudflareHostname)
            XCTAssertEqual(defaults.string(forKey: MobileService.cloudflareURLKey), DevBootstrap.cloudflareMobileURL)
            // Approve automatically stays off for new installs (AGENTS.md).
            XCTAssertFalse(Unattended.isEnabled(defaults: defaults))
            if let certData = DevBootstrap.cloudflareCertData {
                XCTAssertTrue(FileManager.default.fileExists(atPath: certURL.path))
                XCTAssertNoThrow(try CloudflareAccount.parseCertPEM(data: certData))
            }

            // Explicit unpairing prevents re-seeding on later launches.
            let pairingStore = MobileMemoryPairings()
            DevBootstrap.seedMacPairingIfNeeded(
                defaults: defaults,
                existingDeviceIDs: { pairingStore.devices().map(\.id) },
                existingKey: { pairingStore.key(for: $0) },
                save: { id, name, key in
                    try pairingStore.save(MobileDevice(id: id, name: name, pairedAt: Date()), key: key)
                }
            )
            XCTAssertEqual(pairingStore.devices().map(\.id), [DevBootstrap.deviceID])

            pairingStore.remove(DevBootstrap.deviceID)
            DevBootstrap.markMacDeviceUnpaired(DevBootstrap.deviceID, defaults: defaults)
            DevBootstrap.seedMacPairingIfNeeded(
                defaults: defaults,
                existingDeviceIDs: { pairingStore.devices().map(\.id) },
                existingKey: { pairingStore.key(for: $0) },
                save: { id, name, key in
                    try pairingStore.save(MobileDevice(id: id, name: name, pairedAt: Date()), key: key)
                }
            )
            XCTAssertTrue(pairingStore.devices().isEmpty)
        }
    }

    func testDevBootstrapSeedingLeavesApproveAutomaticallyAsItWas() throws {
        for value in [true, false] {
            let suiteName = "DevBootstrapTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(TestDefaults.suite(named: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(value, forKey: Unattended.defaultsKey)

            DevBootstrap.seedMacDefaultsAndCertIfNeeded(
                defaults: defaults,
                containerCertURL: directory.appendingPathComponent("cloudflared-\(value)/cert.pem")
            )

            XCTAssertEqual(Unattended.isEnabled(defaults: defaults), value)
        }
    }
}

final class MobileServerWebSocketWireTests: XCTestCase {
    /// A masked client frame (RFC 6455), as a phone sends it.
    private static func clientFrame(_ payload: Data) -> Data {
        var frame = Data([0x82])
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(0x80 | 127)
            var length = UInt64(payload.count).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        }
        frame.append(contentsOf: [0, 0, 0, 0])  // a zero mask leaves the payload as is
        frame.append(payload)
        return frame
    }

    func testAHelloSizedFrameIsAcceptedBeforeAuthentication() async throws {
        let payload = Data(repeating: 7, count: 2_000)
        let wire = MobileServerWebSocketWire(stream: ScriptedStream([Self.clientFrame(payload)]))
        let received = try await wire.receiveFrame()
        XCTAssertEqual(received, payload)
    }

    func testAnOversizedFrameIsRefusedBeforeAuthentication() async throws {
        let size = MobileServerWebSocketWire.preAuthenticationFrameSize + 1
        let stream = ScriptedStream([Self.clientFrame(Data(repeating: 7, count: size))])
        let wire = MobileServerWebSocketWire(stream: stream)
        do {
            _ = try await wire.receiveFrame()
            XCTFail("a frame over the pre-authentication cap must be refused")
        } catch {
            XCTAssertTrue("\(error)".contains("size limit"), "\(error)")
        }
    }

    func testTheLargeLimitAppliesOnlyAfterAuthentication() async throws {
        let size = MobileServerWebSocketWire.preAuthenticationFrameSize * 4
        let payload = Data(repeating: 9, count: size)
        let wire = MobileServerWebSocketWire(stream: ScriptedStream([Self.clientFrame(payload)]))
        await wire.peerAuthenticated()
        let received = try await wire.receiveFrame()
        XCTAssertEqual(received?.count, size)
    }

    func testAFragmentedMessageIsCappedBeforeAuthentication() async throws {
        let part = Data(repeating: 1, count: MobileServerWebSocketWire.preAuthenticationFrameSize - 1)
        var first = Self.clientFrame(part)
        first[0] = 0x02  // binary, FIN clear
        var second = Self.clientFrame(part)
        second[0] = 0x80  // continuation, FIN set
        let wire = MobileServerWebSocketWire(stream: ScriptedStream([first + second]))
        do {
            _ = try await wire.receiveFrame()
            XCTFail("a message over the pre-authentication cap must be refused")
        } catch {}
    }
}

/// A byte stream that serves the scripted chunks, then reports the peer closed.
private actor ScriptedStream: MobileByteStream {
    private var chunks: [Data]
    init(_ chunks: [Data]) { self.chunks = chunks }

    func receive(timeout: Duration) async throws -> Data {
        guard !chunks.isEmpty else { return Data() }
        return chunks.removeFirst()
    }

    func send(_ data: Data, timeout: Duration) async throws {}
    func close() async {}
}

/// The names of the devices a test's server provider was asked about.
private actor ServedDevices {
    private(set) var names: [String] = []
    func note(_ name: String) { names.append(name) }
}

private actor ActivityRecorder {
    private(set) var all: [[MobileActivityEvent]] = []
    func append(_ batch: [MobileActivityEvent]) { all.append(batch) }
}

private actor InMemoryFrameWire: MobileFrameWire {
    private(set) var sentFrames: [Data] = []
    private var incoming: [Data]

    init(incoming: [Data] = []) {
        self.incoming = incoming
    }

    func sendFrame(_ data: Data) async throws {
        sentFrames.append(data)
    }

    func receiveFrame() async throws -> Data? {
        guard !incoming.isEmpty else { return nil }
        return incoming.removeFirst()
    }

    func close() async {}
}

private final class RecordingActivityLink: MobilePeerLink, @unchecked Sendable {
    let device = MobileDevice(id: "phone-1", name: "Test iPhone", pairedAt: Date())
    private let lock = NSLock()
    private var events: [MobileActivityEvent] = []

    var sent: [MobileActivityEvent] { lock.withLock { events } }

    func call(_ tool: String, _ input: [String: Value]) async throws -> String {
        switch tool {
        case MobileActivityLink.syncTool:
            let request = try MobileCoding.decoder.decode(
                MobileActivitySyncRequest.self,
                from: JSONEncoder().encode(input)
            )
            lock.withLock { events += request.events }
            let acked = request.events.map(\.sequence).max() ?? 0
            return String(
                decoding: try MobileCoding.encoder.encode(MobileActivitySyncResponse(ackedSequence: acked)),
                as: UTF8.self
            )
        case MobileLink.pullTool:
            return String(
                decoding: try MobileCoding.encoder.encode(MobileBatch(sequence: 0, syncedAt: [:], records: [])),
                as: UTF8.self
            )
        default:
            return "{}"
        }
    }

    func close() async {}
}

/// The phone copies the Mac's notes and contacts for Siri from these tools' results.
final class MacEntityParsingTests: XCTestCase {
    func testNotesKeepTitleFolderAndDateAndLeaveOutLockedAndDeleted() throws {
        let page: Value = .object([
            "itemListElement": .array([
                .object([
                    "@id": "A1", "name": "Groceries", "dateModified": "2026-12-07T10:00:00Z",
                    "isPartOf": .object(["@id": "F1", "name": "Home"]),
                ]),
                .object(["@id": "A2", "name": "Diary", "isLocked": true]),
                .object(["@id": "A3", "name": "Old", "isRecentlyDeleted": true]),
                .object(["name": "No id"]),
            ]),
            "nextCursor": "next",
        ])
        let notes = MacEntityParsing.notes(in: page)
        XCTAssertEqual(notes.map(\.id), ["A1"])
        XCTAssertEqual(notes.first?.folder, "Home")
        XCTAssertNotNil(notes.first?.modified)
        XCTAssertEqual(MacEntityParsing.nextCursor(in: page), "next")
    }

    func testContactsReadTheMacsPersonEncoding() throws {
        // contacts_list returns a JSON-LD graph of schema.org people, as the Mac encodes them.
        let json = """
            {"@context":"https://schema.org","@graph":[
              {"@type":"Person","@id":"C1","givenName":"Sarah","familyName":"Ames",
               "telephone":["+1 802 555 0100"],"email":["sarah@example.com"],
               "worksFor":{"@type":"Organization","name":"Blue Cross"}},
              {"@type":"Person","@id":"C2","givenName":"Pat"},
              {"@type":"Person","@id":"C3"}
            ]}
            """
        let result = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        let contacts = MacEntityParsing.contacts(in: result)
        XCTAssertEqual(contacts.map(\.id), ["C1", "C2"])
        XCTAssertEqual(contacts[0].name, "Sarah Ames")
        XCTAssertEqual(contacts[0].organization, "Blue Cross")
        XCTAssertEqual(contacts[0].phoneNumbers, ["+1 802 555 0100"])
        XCTAssertEqual(contacts[0].emailAddresses, ["sarah@example.com"])
        XCTAssertEqual(contacts[1].phoneNumbers, [])
    }

    func testNormalizedWebSocketURLRejectsCleartextRemoteAndIPv6LocalHostIsExact() {
        XCTAssertNil(MobileLink.normalizedWebSocketURL("ws://imcp.example.com/mobile"))
        XCTAssertNil(MobileLink.normalizedWebSocketURL("http://imcp.example.com/mobile"))
        XCTAssertEqual(MobileLink.normalizedWebSocketURL("ws://127.0.0.1:9443/mobile"), "ws://127.0.0.1:9443/mobile")
        XCTAssertEqual(MobileLink.normalizedWebSocketURL("https://imcp.example.com"), "wss://imcp.example.com/mobile")

        XCTAssertTrue(MobileLink.isLocalHost("::1"))
        XCTAssertTrue(MobileLink.isLocalHost("fd7a:115c:a1e0::1"))
        XCTAssertTrue(MobileLink.isLocalHost("fe80::1"))
        XCTAssertFalse(MobileLink.isLocalHost("fc::1"))
        XCTAssertFalse(MobileLink.isLocalHost("fe8::1"))
    }
}
