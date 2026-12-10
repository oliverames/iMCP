import CryptoKit
import XCTest

final class MobileCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCache(key: SymmetricKey = SymmetricKey(size: .bits256)) throws -> MobileCache {
        try MobileCache(url: directory.appendingPathComponent("cache.sqlite"), key: key)
    }

    private func sleep(_ id: String, day: Int, value: String = "asleepCore") -> MobileRecord {
        let start = Date(timeIntervalSince1970: 1_767_225_600 + Double(day) * 86_400)
        return MobileRecord(
            kind: .healthSample,
            id: id,
            key: "sleepAnalysis",
            start: start,
            end: start.addingTimeInterval(3_600),
            payload: try! JSONSerialization.data(withJSONObject: [
                "id": id, "value": value, "marker": "PLAINTEXT-\(id)",
            ])
        )
    }

    func testRoundTripStoresPayloadsEncrypted() async throws {
        let cache = try makeCache()
        let collected = Date(timeIntervalSince1970: 1_767_400_000)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["health": collected],
                records: [sleep("a", day: 0), sleep("b", day: 1)]
            )
        )
        let rows = try await cache.records(.healthSample, key: "sleepAnalysis", limit: 10)
        XCTAssertEqual(rows.map(\.id), ["b", "a"])
        XCTAssertEqual(rows.first?.payload.objectValue?["marker"], "PLAINTEXT-b")
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(syncedAt, collected)
        await cache.close()

        let bytes = try Data(contentsOf: directory.appendingPathComponent("cache.sqlite"))
        XCTAssertNil(bytes.range(of: Data("PLAINTEXT".utf8)), "Payloads must not be stored in plaintext.")
    }

    func testAnotherKeyCannotReadPayloads() async throws {
        let cache = try makeCache()
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [sleep("a", day: 0)]))
        await cache.close()
        let other = try makeCache()
        do {
            _ = try await other.records(.healthSample, key: "sleepAnalysis", limit: 10)
            XCTFail("A different key must not decrypt the cache.")
        } catch {}
    }

    func testAnchoredMergeAppliesUpdatesAndDeletions() async throws {
        let cache = try makeCache()
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: [:],
                records: [sleep("a", day: 0), sleep("b", day: 1), sleep("c", day: 2)]
            )
        )
        try await cache.apply(
            MobileBatch(
                sequence: 2,
                syncedAt: [:],
                records: [.deletion(kind: .healthSample, id: "b"), sleep("c", day: 2, value: "awake")]
            )
        )
        // A replayed batch must not change the result.
        try await cache.apply(
            MobileBatch(sequence: 2, syncedAt: [:], records: [.deletion(kind: .healthSample, id: "b")])
        )
        let rows = try await cache.records(.healthSample, key: "sleepAnalysis", limit: 10)
        XCTAssertEqual(rows.map(\.id), ["c", "a"])
        XCTAssertEqual(rows.first?.payload.objectValue?["value"], "awake")
    }

    func testReplacingAKindDropsRecordsTheSnapshotOmits() async throws {
        let cache = try makeCache()
        func alarm(_ id: String) -> MobileRecord {
            MobileRecord(kind: .alarm, id: id, key: nil, start: nil, end: nil, payload: Data("{}".utf8))
        }
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [alarm("x"), alarm("y")]))
        try await cache.apply(
            MobileBatch(sequence: 2, syncedAt: [:], records: [alarm("y")], replacing: [.alarm])
        )
        let rows = try await cache.records(.alarm, limit: 10)
        XCTAssertEqual(rows.map(\.id), ["y"])
    }

    func testDateWindowAndLimit() async throws {
        let cache = try makeCache()
        try await cache.apply(
            MobileBatch(sequence: 1, syncedAt: [:], records: (0 ..< 5).map { sleep("d\($0)", day: $0) })
        )
        let start = Date(timeIntervalSince1970: 1_767_225_600 + 86_400)
        let end = Date(timeIntervalSince1970: 1_767_225_600 + 3 * 86_400)
        let window = try await cache.records(.healthSample, key: "sleepAnalysis", start: start, end: end, limit: 10)
        XCTAssertEqual(window.map(\.id), ["d2", "d1"])
        let oldest = try await cache.records(.healthSample, limit: 2, ascending: true)
        XCTAssertEqual(oldest.map(\.id), ["d0", "d1"])
    }

    func testIntervalsEndingAtTheStartAreExcluded() async throws {
        let cache = try makeCache()
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        func day(_ offset: Int) -> MobileRecord {
            let start = midnight.addingTimeInterval(Double(offset) * 86_400)
            return MobileRecord(
                kind: .healthStatistic,
                id: "steps-\(offset)",
                key: "stepCount",
                start: start,
                end: start.addingTimeInterval(86_400),
                payload: Data(#"{"sum":1000}"#.utf8)
            )
        }
        let reading = MobileRecord(
            kind: .healthStatistic,
            id: "point",
            key: "stepCount",
            start: midnight.addingTimeInterval(86_400),
            end: nil,
            payload: Data(#"{"sum":1}"#.utf8)
        )
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [day(0), day(1), day(2), reading]))
        let rows = try await cache.records(
            .healthStatistic,
            key: "stepCount",
            start: midnight.addingTimeInterval(86_400),
            end: midnight.addingTimeInterval(2 * 86_400),
            ascending: true
        )
        XCTAssertEqual(rows.map(\.id), ["point", "steps-1"])
    }

    func testBatchForAnOldCacheIDIsRejected() async throws {
        let cache = try makeCache()
        let old = try await cache.cacheID()
        try await cache.deleteAll()
        let applied = try await cache.apply(
            MobileBatch(sequence: 1, syncedAt: ["health": Date()], records: [sleep("a", day: 0)]),
            cacheID: old
        )
        XCTAssertFalse(applied)
        let count = await cache.count(.healthSample)
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(count, 0)
        XCTAssertNil(syncedAt)
    }

    func testDeleteAllRemovesRecordsAndSyncState() async throws {
        let cache = try makeCache()
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: ["health": Date()], records: [sleep("a", day: 0)]))
        try await cache.deleteAll()
        let rows = try await cache.records(.healthSample, limit: 10)
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(rows.count, 0)
        XCTAssertNil(syncedAt)
    }

    func testStaleThresholdPerDomain() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func stale(_ domain: MobileDomain, _ age: TimeInterval?) -> Bool {
            let value = MobileEnvelope.make(
                domain: domain,
                source: .cache,
                syncedAt: age.map { now.addingTimeInterval(-$0) },
                now: now,
                results: []
            )
            return value.objectValue?["stale"] == .bool(true)
        }
        XCTAssertTrue(stale(.health, nil))
        XCTAssertFalse(stale(.health, 60))
        XCTAssertTrue(stale(.health, MobileEnvelope.staleAfter[.health]! + 1))
        XCTAssertTrue(stale(.alarms, MobileEnvelope.staleAfter[.alarms]! + 1))
        for domain in MobileDomain.allCases {
            XCTAssertNotNil(MobileEnvelope.staleAfter[domain], domain.rawValue)
            guard let threshold = MobileEnvelope.staleAfter[domain] else { continue }
            XCTAssertFalse(stale(domain, 60), domain.rawValue)
            XCTAssertFalse(stale(domain, threshold), domain.rawValue)
            XCTAssertTrue(stale(domain, threshold + 1), domain.rawValue)
        }
    }

    func testLocationFixRoundTrip() async throws {
        let cache = try makeCache()
        let fixAt = Date(timeIntervalSince1970: 1_767_225_600)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["location": fixAt],
                records: [
                    MobileRecord(
                        kind: .locationFix,
                        id: "fix-1",
                        key: nil,
                        start: fixAt,
                        end: nil,
                        payload: Data(#"{"latitude":44.47,"longitude":-73.21,"label":"Burlington"}"#.utf8)
                    )
                ]
            )
        )
        let rows = try await cache.records(.locationFix, limit: 1)
        XCTAssertEqual(rows.map(\.id), ["fix-1"])
        XCTAssertEqual(rows.first?.payload.objectValue?["label"], "Burlington")
        XCTAssertEqual(rows.first?.payload.objectValue?["latitude"], .double(44.47))
        let locationSyncedAt = await cache.syncedAt(.location)
        XCTAssertEqual(locationSyncedAt, fixAt)
    }

    func testLiveEnvelopeIsNeverStale() {
        let now = Date()
        let value = MobileEnvelope.make(domain: .health, source: .live, syncedAt: now, now: now, results: [])
        XCTAssertEqual(value.objectValue?["source"], "live")
        XCTAssertEqual(value.objectValue?["stale"], false)
        XCTAssertNotNil(value.objectValue?["synced_at"]?.stringValue)
    }
}

final class MobileServiceOfflineTests: XCTestCase {
    private func makeService() throws -> (MobileService, MobileCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        return (MobileService(cache: cache, reconnectGrace: .milliseconds(50)), cache, directory)
    }

    func testOfflineReadsAnswerFromTheCacheWithSyncTime() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let syncedAt = Date().addingTimeInterval(-60)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["health": syncedAt],
                records: [
                    MobileRecord(
                        kind: .workout,
                        id: "w1",
                        key: "running",
                        start: syncedAt.addingTimeInterval(-3_600),
                        end: syncedAt.addingTimeInterval(-1_800),
                        payload: Data(#"{"id":"w1","activity_type":"running"}"#.utf8)
                    )
                ]
            )
        )
        let value = try await service.call("workouts_fetch", [:])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["source"], "cache")
        XCTAssertEqual(object["stale"], false)
        XCTAssertNotNil(object["synced_at"]?.stringValue)
        XCTAssertEqual(object["results"]?.arrayValue?.count, 1)
    }

    func testEmptyHealthResultsMentionDeniedAccess() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await service.call("health_fetch", ["type": "sleepAnalysis"])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["stale"], true)
        XCTAssertEqual(object["synced_at"], .null)
        XCTAssertTrue(object["note"]?.stringValue?.contains("denied") == true)
    }

    func testWritesNeedTheiOSApp() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await service.call("timers_create", ["title": "Tea", "duration_seconds": 180])
            XCTFail("Creating a timer must need a live connection.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("iPhone or iPad"))
        }
    }

    func testOfflineCallsValidateArguments() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await service.call("workouts_fetch", ["limit": "ten"])
            XCTFail("Mistyped arguments must be rejected.")
        } catch {}
    }

    func testStatusReportsPairingAndSyncState() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await service.call("mobile_status", [:])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["connected"], false)
        XCTAssertNotNil(object["services"]?.objectValue?["health"])
        XCTAssertEqual(object["services"]?.objectValue?["health"]?.objectValue?["stale"], true)
    }

    /// The phone's services as `setPhoneStatus` keeps them: `services.<domain>.enabled`.
    private func phoneStatus(domains: [String]) -> Value {
        .object([
            "services": .object(
                Dictionary(uniqueKeysWithValues: domains.map { ($0, Value.object(["enabled": .bool(true)])) })
            )
        ])
    }

    func testRoutedToolWithoutALinkFallsBackToTheMacTool() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.setPhoneStatus(phoneStatus(domains: ["contacts"]))
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        let routed = await service.routedTool(tool)
        XCTAssertNil(routed, "Without a link the Mac's own contacts tool runs.")
    }

    func testRoutedLocationCurrentAnswersFromTheCachedFixWithoutALink() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.setPhoneStatus(phoneStatus(domains: ["location"]))
        let fixAt = Date(timeIntervalSince1970: 1_767_225_600)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["location": fixAt],
                records: [
                    MobileRecord(
                        kind: .locationFix,
                        id: "fix-1",
                        key: nil,
                        start: fixAt,
                        end: nil,
                        payload: Data(#"{"latitude":44.47,"longitude":-73.21,"label":"Burlington"}"#.utf8)
                    )
                ]
            )
        )
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .location, backend: service).first { $0.name == "location_current" }
        )
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        let value = try await routed.callAsFunction([:])
        XCTAssertEqual(value.objectValue?["label"], "Burlington")
        XCTAssertEqual(value.objectValue?["latitude"], .double(44.47))
    }

    func testRoutedToolForwardsToTheConnectedPhone() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        let pairings = MobileMemoryPairings()
        let device = MobileDevice(id: "phone-1", name: "Phone", pairedAt: Date())
        try pairings.save(device, key: SymmetricKey(size: .bits256))
        let service = MobileService(
            cache: cache,
            pairings: pairings,
            reconnectGrace: .milliseconds(50),
            advertise: false,
            pollInterval: .seconds(60)
        )
        let link = RoutedFakeLink(device: device)
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        let value = try await routed.callAsFunction(["name": "Ada"])
        XCTAssertEqual(value.objectValue?["results"]?.arrayValue?.first?.objectValue?["given_name"], "Ada")
        XCTAssertEqual(link.calls.filter { $0.tool == "contacts_search" }.count, 1)
        await service.stop()
    }

    private func makeRoutedService(
        defaults: UserDefaults,
        statusJSON: String = #"{"services":{"contacts":{"enabled":true},"location":{"enabled":true}}}"#
    ) throws -> (MobileService, URL, RoutedFakeLink) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        let pairings = MobileMemoryPairings()
        let device = MobileDevice(id: "phone-1", name: "Phone", pairedAt: Date())
        try pairings.save(device, key: SymmetricKey(size: .bits256))
        let service = MobileService(
            cache: cache,
            pairings: pairings,
            defaults: defaults,
            reconnectGrace: .milliseconds(50),
            advertise: false,
            pollInterval: .seconds(60)
        )
        return (service, directory, RoutedFakeLink(device: device, statusJSON: statusJSON))
    }

    /// A first sighting of the phone's domains writes no preference, so a
    /// domain nobody has turned on yet never enters the synced settings as
    /// "off" — that false is what turned domains back off on the phone after
    /// the person turned them on there. A stamped toggle syncs both ways, and
    /// a stamp older than the synced one never overwrites it: the newest
    /// change is the one kept.
    func testPhoneDomainPreferencesSyncOnlyObservedChanges() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let allOff =
            #"{"services":{"device":{"enabled":false},"contacts":{"enabled":false},"location":{"enabled":false}}}"#
        let (service, directory, link) = try makeRoutedService(defaults: defaults, statusJSON: allOff)
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        _ = try await service.call("mobile_status", [:])
        for domain in [MobileDomain.device, .contacts, .location] {
            XCTAssertNil(
                defaults.object(forKey: domain.preferenceKey),
                "A first sighting of \(domain.rawValue) must not write a preference."
            )
            XCTAssertNil(defaults.object(forKey: domain.preferenceTimeKey))
        }
        let turnedOnAt = "2026-12-10T12:00:00.000Z"
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":true,"enabled_at":"\#(turnedOnAt)"},"contacts":{"enabled":true,"enabled_at":"\#(turnedOnAt)"},"location":{"enabled":true,"enabled_at":"\#(turnedOnAt)"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        for domain in [MobileDomain.device, .contacts, .location] {
            XCTAssertEqual(defaults.bool(forKey: domain.preferenceKey), true)
            XCTAssertEqual(
                defaults.object(forKey: domain.preferenceTimeKey) as? Date,
                MobileArguments.parse(turnedOnAt)
            )
        }
        // An older stamp arriving later is stale: the newer toggle stays kept.
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":false,"enabled_at":"2026-12-10T11:00:00.000Z"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        XCTAssertEqual(defaults.bool(forKey: MobileDomain.device.preferenceKey), true)
        XCTAssertEqual(
            defaults.object(forKey: MobileDomain.device.preferenceTimeKey) as? Date,
            MobileArguments.parse(turnedOnAt)
        )
        // A newer stamp wins, in either direction.
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":false,"enabled_at":"2026-12-10T13:00:00.000Z"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        XCTAssertEqual(defaults.bool(forKey: MobileDomain.device.preferenceKey), false)
        XCTAssertEqual(
            defaults.object(forKey: MobileDomain.device.preferenceTimeKey) as? Date,
            MobileArguments.parse("2026-12-10T13:00:00.000Z")
        )
        await service.stop()
    }

    func testServerOrderDecidesBetweenThisMacAndThePhone() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("test-mac", forKey: HubIdentity.DefaultsKey.ownNode)
        defaults.set("example.com", forKey: HubIdentity.DefaultsKey.nodeDomain)
        let (service, directory, link) = try makeRoutedService(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        // This Mac ahead of iOS: the Mac's own tool runs.
        defaults.set(["test-mac", "ios"], forKey: SyncedSettings.serverOrderKey)
        let macFirst = await service.routedTool(tool)
        XCTAssertNil(macFirst)
        // iOS ahead of this Mac: the call goes to the phone.
        defaults.set(["ios", "test-mac"], forKey: SyncedSettings.serverOrderKey)
        let phoneFirst = await service.routedTool(tool)
        XCTAssertNotNil(phoneFirst)
        await service.stop()
    }
}

/// A phone connection for routed-tool tests: answers the status, sync and contacts calls the
/// service makes around a routed call, and records what it was sent.
private final class RoutedFakeLink: MobilePeerLink, @unchecked Sendable {
    struct Call {
        let tool: String
        let input: [String: Value]
    }

    let device: MobileDevice
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var status: String

    init(
        device: MobileDevice,
        statusJSON: String = #"{"services":{"contacts":{"enabled":true},"location":{"enabled":true}}}"#
    ) {
        self.device = device
        status = statusJSON
    }

    func setStatusJSON(_ json: String) {
        lock.withLock { status = json }
    }

    var calls: [Call] { lock.withLock { recorded } }

    func call(_ tool: String, _ input: [String: Value]) async throws -> String {
        lock.withLock { recorded.append(Call(tool: tool, input: input)) }
        switch tool {
        case MobileTools.statusTool:
            return lock.withLock { status }
        case MobileLink.pullTool:
            return String(
                decoding: try MobileCoding.encoder.encode(MobileBatch(sequence: 0, syncedAt: [:], records: [])),
                as: UTF8.self
            )
        case MobileConfigLink.applyTool:
            return #"{"revision":1,"applied":true}"#
        case "contacts_search":
            return #"{"results":[{"given_name":"\#(input["name"]?.stringValue ?? "")"}]}"#
        default:
            return "{}"
        }
    }

    func close() async {}
}
