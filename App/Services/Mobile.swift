import CryptoKit
import Foundation
import MCP
import Network
import OSLog
import Security

/// Transport endpoints advertised by the Mac for remote iPhone/iPad connectivity.
struct MobileRemoteEndpoints: Equatable, Sendable {
    var tailnetHost: String?
    var tailnetPort: UInt16?
    var funnelURL: String?
    var cloudflareURL: String?
}

/// Bounded ring-buffer activity log on the Mac, persisted in Application Support.
actor MobileActivityStore {
    static let maxEvents = 500

    private static let log = Logger.service("mobile")

    private struct Snapshot: Codable {
        var nextSequence: Int64
        var events: [MobileActivityEvent]
        var ackedByDevice: [String: Int64]
    }

    private let url: URL
    private let maxEvents: Int
    private let saveDebounce: Duration
    private var nextSequence: Int64 = 1
    private var events: [MobileActivityEvent] = []
    private var ackedByDevice: [String: Int64] = [:]
    private var saveTask: Task<Void, Never>?
    private var isDirty = false

    init(url: URL, maxEvents: Int = MobileActivityStore.maxEvents, saveDebounce: Duration = .zero) throws {
        self.url = url
        self.maxEvents = max(1, maxEvents)
        self.saveDebounce = saveDebounce
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            do {
                let snapshot = try MobileCoding.decoder.decode(Snapshot.self, from: data)
                self.nextSequence = max(1, snapshot.nextSequence)
                self.events = Array(snapshot.events.suffix(self.maxEvents))
                self.ackedByDevice = snapshot.ackedByDevice
                if let maxSeq = self.events.map(\.sequence).max(), self.nextSequence <= maxSeq {
                    self.nextSequence = maxSeq + 1
                }
            } catch {
                Self.log.error(
                    "Couldn't decode the mobile activity log: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    static func standard() throws -> MobileActivityStore {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("Mobile", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try MobileActivityStore(
            url: directory.appendingPathComponent("activity.json"),
            saveDebounce: .milliseconds(500)
        )
    }

    @discardableResult
    func record(_ event: MobileActivityEvent) -> MobileActivityEvent {
        var recorded = event
        recorded.sequence = nextSequence
        nextSequence += 1
        events.append(recorded)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        scheduleSave()
        return recorded
    }

    func allEvents() -> [MobileActivityEvent] {
        events
    }

    func ackedSequence(for deviceID: String) -> Int64 {
        ackedByDevice[deviceID] ?? 0
    }

    func pendingEvents(for deviceID: String, limit: Int = 100) -> [MobileActivityEvent] {
        let floor = ackedByDevice[deviceID] ?? 0
        return Array(events.filter { $0.sequence > floor }.prefix(max(1, limit)))
    }

    func acknowledge(_ sequence: Int64, for deviceID: String) {
        let current = ackedByDevice[deviceID] ?? 0
        guard sequence > current else { return }
        ackedByDevice[deviceID] = sequence
        scheduleSave()
    }

    func resetAcknowledgement(for deviceID: String) {
        guard ackedByDevice.removeValue(forKey: deviceID) != nil else { return }
        scheduleSave()
    }

    func clear() {
        events.removeAll()
        flush()
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        isDirty = false
        writeSnapshot()
    }

    private func scheduleSave() {
        guard saveDebounce > .zero else {
            writeSnapshot()
            return
        }
        isDirty = true
        guard saveTask == nil else { return }
        let delay = saveDebounce
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flushIfDirty()
        }
    }

    private func flushIfDirty() {
        saveTask = nil
        guard isDirty else { return }
        isDirty = false
        writeSnapshot()
    }

    private func writeSnapshot() {
        let snapshot = Snapshot(nextSequence: nextSequence, events: events, ackedByDevice: ackedByDevice)
        let data: Data
        do {
            data = try MobileCoding.encoder.encode(snapshot)
        } catch {
            Self.log.error(
                "Couldn't encode the mobile activity log: \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            Self.log.error(
                "Couldn't write the mobile activity log: \(error.localizedDescription, privacy: .private)"
            )
        }
    }
}

/// Serves the Health and Alarms tools from iMCP on a paired iPhone or iPad.
///
/// HealthKit and AlarmKit data stays on the phone,
/// so the iOS app implements the tools from `MobileTools`.
/// When the phone is connected, calls go to it live;
/// otherwise read-only calls answer from `MobileCache`,
/// the copy of the data that the phone last sent,
/// and every answer says when that was.
actor MobileService: MobileBackend {
    static let shared = MobileService(isEnabled: { MobileService.isAnyServiceEnabled() || RemoteApprovals.isEnabled })

    static let transportModeKey = "mobileTransportMode"
    static let tailscaleVPNEnabledKey = "mobileTailscaleVPNEnabled"
    static let tailscaleHostOverrideKey = "mobileTailscaleHost"
    static let remotePortKey = "mobileRemotePort"
    static let cloudflareEnabledKey = "mobileCloudflareEnabled"
    static let cloudflareURLKey = "mobileCloudflareURL"
    static let cloudflareLocalPortKey = "mobileCloudflareLocalPort"
    /// The order the owner chose for the routes the Mac offers, as `MobileRouteKind` raw values.
    static let routeOrderKey = "mobileRouteOrder"
    /// Routes the owner turned off, as `MobileRouteKind` raw values.
    static let disabledRoutesKey = "mobileDisabledRoutes"
    /// Whether the Mac tells the phone to show activity history. On unless turned off.
    static let activityHistoryKey = "mobileActivityHistoryEnabled"
    /// The hub arrangement's paused list, mirrored here so routing reads it without the hub controller.
    static let sourcePausedKey = "serverSourcePaused"

    private let log = Logger.service("mobile")
    private var cache: MobileCache?
    private var activityStore: MobileActivityStore?
    private let pairings: any MobilePairingStore
    private let defaults: UserDefaults
    private let ledger: MobileConfigurationLedger
    private let reconnectGrace: Duration
    private let livenessTimeout: Duration
    private let activityStoreOpener: @Sendable () throws -> MobileActivityStore
    private let advertise: Bool
    private let pollInterval: Duration
    private let codeLifetime: TimeInterval
    private let isEnabled: @Sendable () -> Bool
    private var listener: NWListener?
    private var webSocketListener: NWListener?
    private var webSocketListeningPort: UInt16?
    private var listenerUpdate: Task<Void, Error>?
    private var port: NWEndpoint.Port = .any
    private var pendingPairing: (code: MobilePairingCode, expires: Date)?
    private var expiryTask: Task<Void, Never>?
    private var link: (any MobilePeerLink)?
    private var syncTask: Task<Void, Never>?
    private var draining = false
    private var needsDrain = false
    private var syncingActivity = false
    private var needsActivitySync = false
    private var lastPairingError: String?
    private var advertisedTailnetHost: String?
    private var advertisedFunnelURL: String?
    private var bridgedLoopbackPorts: Set<UInt16> = []

    /// How long a pairing code works after iMCP shows it.
    static let pairingLifetime: TimeInterval = 600

    /// - Parameters:
    ///   - codeLifetime: How long a pairing code works.
    ///   - isEnabled: Whether a mobile service is on.
    ///     While none is, the Mac listens only for a pairing code.
    init(
        cache: MobileCache? = nil,
        activityStore: MobileActivityStore? = nil,
        pairings: any MobilePairingStore = MobileKeychainPairings(),
        defaults: UserDefaults = .standard,
        reconnectGrace: Duration = .seconds(5),
        livenessTimeout: Duration = .seconds(3),
        activityStoreOpener: @escaping @Sendable () throws -> MobileActivityStore = { try .standard() },
        advertise: Bool = true,
        pollInterval: Duration = .seconds(15),
        codeLifetime: TimeInterval = MobileService.pairingLifetime,
        isEnabled: @escaping @Sendable () -> Bool = { true }
    ) {
        self.cache = cache
        self.activityStore = activityStore
        self.pairings = pairings
        self.defaults = defaults
        ledger = MobileConfigurationLedger(defaults: defaults)
        self.reconnectGrace = reconnectGrace
        self.livenessTimeout = livenessTimeout
        self.activityStoreOpener = activityStoreOpener
        self.advertise = advertise
        self.pollInterval = pollInterval
        self.codeLifetime = codeLifetime
        self.isEnabled = isEnabled
        if pairings is MobileKeychainPairings {
            DevBootstrap.seedMacPairingIfNeeded(
                existingDeviceIDs: { pairings.devices().map(\.id) },
                existingKey: { pairings.key(for: $0) },
                save: { id, name, key in
                    try pairings.save(MobileDevice(id: id, name: name, pairedAt: Date()), key: key)
                }
            )
        }
    }

    /// Whether Health or Alarms is on in iMCP,
    /// or "Approve on iPhone" is on with a paired device.
    nonisolated static func isAnyServiceEnabled(
        defaults: UserDefaults = .standard,
        hasPairedDevice: @autoclosure () -> Bool = MobileService.shared.hasPairedDevice
    ) -> Bool {
        [
            "alarmsEnabled", "deviceEnabled", "healthEnabled", "contactsEnabled", "locationEnabled",
            "calendarEnabled", "remindersEnabled", "homeEnabled",
        ].contains { defaults.bool(forKey: $0) }
            || (RemoteApprovals.isEnabled(in: defaults) && hasPairedDevice())
    }

    /// Saves the order of the routes that the Mac offers.
    nonisolated static func setRouteOrder(_ order: [MobileRouteKind], defaults: UserDefaults = .standard) {
        defaults.set(order.map(\.rawValue), forKey: routeOrderKey)
    }

    /// Turns a route on or off. Tailscale VPN and Cloudflare Tunnel use the settings that already switch them.
    nonisolated static func setRoute(_ kind: MobileRouteKind, enabled: Bool, defaults: UserDefaults = .standard) {
        switch kind {
        case .tailscaleVPN:
            defaults.set(enabled, forKey: tailscaleVPNEnabledKey)
        case .cloudflare:
            // A managed tunnel can keep Cloudflare on without this key, so the choice is also kept as a disabled route.
            defaults.set(enabled, forKey: cloudflareEnabledKey)
            fallthrough
        case .local, .tailscaleFunnel:
            var disabled = Set(defaults.stringArray(forKey: disabledRoutesKey) ?? [])
            if enabled { disabled.remove(kind.rawValue) } else { disabled.insert(kind.rawValue) }
            defaults.set(disabled.sorted(), forKey: disabledRoutesKey)
        }
    }

    /// Whether `service` is one of the services that this actor serves.
    nonisolated static func serves(_ service: any Service) -> Bool {
        // By name, so this file does not depend on every service's file being in every target.
        [
            "HealthService", "AlarmsService", "DeviceService", "ContactsService", "LocationService",
            "CalendarService", "RemindersService", "HomeService",
        ].contains(service.serviceID)
    }

    /// Opens the cache and listens for paired devices, if there are any.
    func start() async throws {
        _ = try openCache()
        try await updateListener()
    }

    var isStarted: Bool { cache != nil }

    /// The port that the listener uses, or nil when iMCP isn't listening.
    var listeningPort: UInt16? { listener == nil ? nil : port.rawValue }

    /// The port that the local WebSocket loopback listener uses (for Cloudflare Tunnel), or nil when stopped.
    var webSocketPort: UInt16? { webSocketListener == nil ? nil : webSocketListeningPort }

    /// Starts or stops listening after Health, Alarms, or "Approve on iPhone" changes.
    /// When none is active, also closes the connection to the phone.
    func servicesChanged() async {
        if !isEnabled() { await disconnect() }
        do {
            try await updateListener()
        } catch {
            log.error("\(error.localizedDescription, privacy: .public)")
        }
    }

    /// Re-applies transport settings (e.g., Cloudflare loopback listener) after settings change.
    func applyTransportSettings() async {
        do {
            try await updateListener()
        } catch {
            log.error("Couldn't update mobile transport listeners: \(error.localizedDescription, privacy: .public)")
        }
        await pushConfiguration()
    }

    /// Updates the Tailscale VPN host and Tailscale Funnel WebSocket URL from `RemoteAccessServer`.
    func updateRemoteEndpoints(tailnetHost: String?, funnelURL: String?) {
        let trimmedHost = tailnetHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.advertisedTailnetHost = (trimmedHost?.isEmpty == false) ? trimmedHost : nil
        self.advertisedFunnelURL = MobileLink.normalizedWebSocketURL(funnelURL)
        Task { await pushConfiguration() }
    }

    /// The Mac's settings and live addresses, as the configuration is built from them.
    var currentState: MobileMacState {
        let mode =
            defaults.string(forKey: Self.transportModeKey).flatMap(MobileTransportMode.init(rawValue:)) ?? .automatic
        var disabled = Set(
            (defaults.stringArray(forKey: Self.disabledRoutesKey) ?? []).compactMap(MobileRouteKind.init(rawValue:))
        )
        var host: String?
        if defaults.object(forKey: Self.tailscaleVPNEnabledKey) as? Bool ?? true {
            let override = defaults.string(forKey: Self.tailscaleHostOverrideKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            host = (override?.isEmpty == false) ? override : advertisedTailnetHost
        } else {
            disabled.insert(.tailscaleVPN)
        }
        let storedPort = defaults.integer(forKey: Self.remotePortKey)
        let effectivePort =
            (storedPort > 0 && storedPort <= Int(UInt16.max)) ? UInt16(storedPort) : MobileLink.defaultRemotePort
        let tunnelHostname = defaults.string(forKey: "cloudflareTunnelHostname")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tunnelEnabled = defaults.bool(forKey: "cloudflareTunnelEnabled") && tunnelHostname?.isEmpty == false
        var cloudflareURL: String?
        if defaults.bool(forKey: Self.cloudflareEnabledKey) || tunnelEnabled {
            let configured = defaults.string(forKey: Self.cloudflareURLKey)
            let derived = tunnelHostname.flatMap { $0.isEmpty ? nil : "wss://\($0)\(MobileLink.mobileWebSocketPath)" }
            cloudflareURL = MobileLink.normalizedWebSocketURL(configured ?? derived)
        } else {
            disabled.insert(.cloudflare)
        }
        // With the hub, the phone always tries this Mac on the home network first and then the hub's address,
        // which reaches whichever Mac answers. The route settings are set aside (Oliver, 2026-12-07).
        if let hub = HubIdentity.joined(defaults: defaults) {
            return MobileMacState(
                macName: Host.current().localizedName ?? "Mac",
                service: Self.serviceName,
                recommendedMode: .automatic,
                order: [.local, .cloudflare],
                disabled: [.tailscaleVPN, .tailscaleFunnel],
                tailnetHost: nil,
                tailnetPort: nil,
                funnelURL: nil,
                cloudflareURL: MobileLink.normalizedWebSocketURL(
                    "wss://\(hub.hubHost)\(MobileLink.mobileWebSocketPath)"
                ),
                features: MobileFeatures(
                    approvals: RemoteApprovals.isEnabled(in: defaults),
                    activityHistory: defaults.object(forKey: Self.activityHistoryKey) as? Bool ?? true,
                    domains: phoneDomainPreferences(),
                    domainTimes: phoneDomainTimes()
                )
            )
        }
        return MobileMacState(
            macName: Host.current().localizedName ?? "Mac",
            service: Self.serviceName,
            recommendedMode: mode,
            order: (defaults.stringArray(forKey: Self.routeOrderKey) ?? []).compactMap(MobileRouteKind.init(rawValue:)),
            disabled: disabled,
            tailnetHost: host,
            tailnetPort: host != nil ? effectivePort : nil,
            funnelURL: advertisedFunnelURL,
            cloudflareURL: cloudflareURL,
            features: MobileFeatures(
                approvals: RemoteApprovals.isEnabled(in: defaults),
                activityHistory: defaults.object(forKey: Self.activityHistoryKey) as? Bool ?? true
            )
        )
    }

    /// Every synced phone-domain preference the Macs hold, or nil when none
    /// are set. The phone's own switches are authoritative; this mirror is
    /// how the Macs keep each other's settings in sync.
    private func phoneDomainPreferences() -> [String: Bool]? {
        var preferences: [String: Bool] = [:]
        for domain in MobileDomain.allCases {
            if let value = defaults.object(forKey: domain.preferenceKey) as? Bool {
                preferences[domain.rawValue] = value
            }
        }
        return preferences.isEmpty ? nil : preferences
    }

    /// When each synced phone-domain toggle happened, beside `phoneDomainPreferences()`.
    private func phoneDomainTimes() -> [String: Date]? {
        var times: [String: Date] = [:]
        for domain in MobileDomain.allCases {
            if let value = defaults.object(forKey: domain.preferenceTimeKey) as? Date {
                times[domain.rawValue] = value
            }
        }
        return times.isEmpty ? nil : times
    }

    /// What the Mac offers, with the revision that this offer has.
    /// The revision goes up when the offer changes and never otherwise.
    var currentConfiguration: MobileConfiguration {
        ledger.configuration(for: currentState)
    }

    /// The revision that `device` last said it applied, or nil if it hasn't said.
    func appliedConfigurationRevision(for device: String) -> Int? {
        ledger.appliedRevision(for: device)
    }

    /// What the Mac offers a phone from before configurations existed.
    /// A route that the owner turned off is left out.
    var currentEndpoints: MobileRemoteEndpoints {
        let offered = MobileConfigurationBuilder.build(currentState, revision: 0)
        guard currentState.recommendedMode != .localOnly else { return MobileRemoteEndpoints() }
        return MobileRemoteEndpoints(
            tailnetHost: offered.tailnetHost,
            tailnetPort: offered.tailnetPort,
            funnelURL: offered.funnelURL,
            cloudflareURL: offered.cloudflareURL
        )
    }

    var isConnected: Bool { link != nil }

    var connectedDevice: MobileDevice? { link?.device }

    var connectedTransport: MobileTransportMode? { link?.transportMode }

    var devices: [MobileDevice] { pairings.devices() }

    var cacheID: String {
        get async {
            let cache: MobileCache
            do {
                cache = try openCache()
            } catch {
                log.error("Couldn't open the mobile cache: \(error.localizedDescription, privacy: .private)")
                return ""
            }
            do {
                return try await cache.cacheID()
            } catch {
                log.error("Couldn't read the mobile cache ID: \(error.localizedDescription, privacy: .private)")
                return ""
            }
        }
    }

    private func openCache() throws -> MobileCache {
        if let cache { return cache }
        let cache = try MobileCache.standard()
        self.cache = cache
        return cache
    }

    func syncedAt(_ domain: MobileDomain) async -> Date? {
        let cache: MobileCache
        do {
            cache = try openCache()
        } catch {
            log.error("Couldn't open the mobile cache: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        return await cache.syncedAt(domain)
    }

    /// Deletes the Mac's copy of mobile data.
    /// The phone sends its data again the next time it connects.
    func deleteCache() async throws {
        try await openCache().deleteAll()
    }

    func stop() async {
        expiryTask?.cancel()
        expiryTask = nil
        _ = await listenerUpdate?.result
        await stopListener()
        await stopWebSocketListener()
        syncTask?.cancel()
        syncTask = nil
        let current = link
        link = nil
        await current?.close()
    }

    // MARK: - Listener

    /// The Bonjour name that the iPhone or iPad looks for.
    nonisolated static var serviceName: String {
        let name = "iMCP on \(Host.current().localizedName ?? "Mac")"
        var bytes = 0
        return String(
            name.prefix { character in
                bytes += character.utf8.count
                return bytes <= 63
            }
        )
    }

    /// Listens while a device is paired and a mobile service is on,
    /// or while a pairing code is on screen,
    /// and stops listening otherwise.
    /// A running listener restarts so that it has the current keys.
    ///
    /// Updates run one at a time,
    /// so two callers can't start two listeners on the same port.
    private func updateListener() async throws {
        let previous = listenerUpdate
        let update = Task {
            _ = await previous?.result
            try await self.applyListenerKeys()
        }
        listenerUpdate = update
        try await update.value
    }

    private func applyListenerKeys() async throws {
        var keys: [(identity: Data, key: SymmetricKey)] = []
        if isEnabled() {
            keys = pairings.devices().compactMap { device in
                pairings.key(for: device.id).map { (MobileLink.deviceIdentity(device.id), $0) }
            }
        }
        if let pending = pendingPairing, pending.expires > Date() {
            keys.append(
                (
                    MobileLink.pairingIdentity(pending.code.pairingID),
                    MobileLink.pairingKey(secret: pending.code.secret)
                )
            )
        }
        await stopListener()
        if keys.isEmpty {
            await stopWebSocketListener()
            return
        }
        try await startListening(keys: keys)
        if advertise {
            await stopWebSocketListener()
            if defaults.bool(forKey: Self.cloudflareEnabledKey) {
                let storedPort = defaults.integer(forKey: Self.cloudflareLocalPortKey)
                let wsPort =
                    (storedPort > 0 && storedPort <= Int(UInt16.max))
                    ? UInt16(storedPort)
                    : MobileLink.defaultWebSocketPort
                try? await startWebSocketListener(port: wsPort)
            }
        }
    }

    /// Starts the TLS listener with `keys`.
    private func startListening(keys: [(identity: Data, key: SymmetricKey)]) async throws {
        let parameters = MobileTLS.parameters(keys: keys)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        if advertise {
            listener.service = NWListener.Service(name: Self.serviceName, type: MobileLink.serviceType)
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        self.listener = listener
        let ready: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    gate.resume(returning: listener?.port?.rawValue ?? 0)
                case .failed(let error):
                    gate.resume(
                        throwing: MobileError("iMCP+ can't listen for an iPhone or iPad: \(error.localizedDescription)")
                    )
                case .cancelled:
                    gate.resume(throwing: MobileError("The listener for iPhone and iPad connections stopped."))
                default: break
                }
            }
            listener.start(queue: .global())
        }
        // Keep the same port when the listener restarts after pairing changes.
        port = NWEndpoint.Port(rawValue: ready) ?? .any
    }

    /// Starts the local loopback WebSocket listener for Cloudflare Tunnel (`127.0.0.1:<port>`).
    func startWebSocketListener(port wsPort: UInt16 = 0) async throws {
        await stopWebSocketListener()
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        let endpointPort: NWEndpoint.Port = wsPort == 0 ? .any : (NWEndpoint.Port(rawValue: wsPort) ?? .any)
        let listener = try NWListener(using: parameters, on: endpointPort)
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.acceptLoopbackWebSocket(connection) }
        }
        self.webSocketListener = listener
        let ready: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    gate.resume(returning: listener?.port?.rawValue ?? 0)
                case .failed(let error):
                    gate.resume(
                        throwing: MobileError("iMCP+ can't listen for WebSocket tunnels: \(error.localizedDescription)")
                    )
                case .cancelled:
                    gate.resume(throwing: MobileError("The WebSocket tunnel listener stopped."))
                default: break
                }
            }
            listener.start(queue: .global())
        }
        self.webSocketListeningPort = ready
    }

    private func stopWebSocketListener() async {
        guard let listener = webSocketListener else { return }
        webSocketListener = nil
        webSocketListeningPort = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ResumeOnce(continuation)
            listener.stateUpdateHandler = { state in
                if case .cancelled = state { gate.resume(returning: ()) }
            }
            listener.cancel()
            Task {
                try? await Task.sleep(for: .seconds(2))
                gate.resume(returning: ())
            }
        }
    }

    /// Cancels the listener and waits until it releases its port.
    private func stopListener() async {
        guard let listener else { return }
        self.listener = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ResumeOnce(continuation)
            listener.stateUpdateHandler = { state in
                if case .cancelled = state { gate.resume(returning: ()) }
            }
            listener.cancel()
            Task {
                try? await Task.sleep(for: .seconds(2))
                gate.resume(returning: ())
            }
        }
    }

    // MARK: - Pairing

    /// Creates a one-time pairing code for the QR code in Settings.
    func beginPairing() async throws -> MobilePairingCode {
        var secret = Data(count: 32)
        var id = Data(count: 9)
        guard
            secret.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) })
                == errSecSuccess,
            id.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 9, $0.baseAddress!) }) == errSecSuccess
        else { throw MobileError("iMCP+ couldn't create a pairing code.") }
        let endpoints = currentEndpoints
        let code = MobilePairingCode(
            service: Self.serviceName,
            pairingID: id.base64URLEncodedString(),
            secret: secret,
            tailnetHost: endpoints.tailnetHost,
            tailnetPort: endpoints.tailnetPort,
            funnelURL: endpoints.funnelURL,
            cloudflareURL: endpoints.cloudflareURL
        )
        let expires = Date().addingTimeInterval(codeLifetime)
        pendingPairing = (code, expires)
        lastPairingError = nil
        _ = try openCache()
        scheduleExpiry(of: code, at: expires)
        try await updateListener()
        return code
    }

    func cancelPairing() async {
        guard pendingPairing != nil else { return }
        await endPairing()
    }

    /// Forgets the pairing code and stops listening if nothing else needs the listener.
    private func endPairing() async {
        pendingPairing = nil
        expiryTask?.cancel()
        expiryTask = nil
        try? await updateListener()
    }

    /// Removes the pairing code's key from the listener when the code expires.
    private func scheduleExpiry(of code: MobilePairingCode, at expires: Date) {
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.expire(code)
        }
    }

    private func expire(_ code: MobilePairingCode) async {
        guard pendingPairing?.code == code else { return }
        log.notice("The pairing code expired")
        await endPairing()
    }

    var isPairing: Bool { pendingPairing.map { $0.expires > Date() } ?? false }

    /// The reason the last connection attempt was refused, for Settings.
    var pairingError: String? { lastPairingError }

    /// Forgets a paired device and closes its connection.
    /// When no paired device remains,
    /// also deletes the Mac's copy of mobile data.
    func unpair(_ device: String) async {
        pairings.remove(device)
        if pairings is MobileKeychainPairings {
            DevBootstrap.markMacDeviceUnpaired(device)
        }
        ledger.forget(device)
        await activityStore?.resetAcknowledgement(for: device)
        if let current = link, current.device.id == device {
            link = nil
            syncTask?.cancel()
            await current.close()
        }
        await closeToolSessions(for: device)
        // A device paired again starts with Siri's changes off.
        SiriWrites.setAllowed(false, for: device)
        if pairings.devices().isEmpty {
            do {
                try await deleteCache()
            } catch {
                log.error("Couldn't delete the mobile cache: \(error.localizedDescription, privacy: .public)")
            }
        }
        try? await updateListener()
    }

    private struct Refusal: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func makeWelcome(
        ok: Bool,
        error: String? = nil,
        exchange: Data? = nil,
        proof: String? = nil
    ) -> MobileWelcome {
        let endpoints = ok ? currentEndpoints : MobileRemoteEndpoints()
        return MobileWelcome(
            ok: ok,
            error: error,
            mac: ok ? Self.serviceName : nil,
            exchange: exchange,
            proof: proof,
            tailnetHost: endpoints.tailnetHost,
            tailnetPort: endpoints.tailnetPort,
            funnelURL: endpoints.funnelURL,
            cloudflareURL: endpoints.cloudflareURL,
            configuration: ok ? currentConfiguration : nil
        )
    }

    /// Checks a hello against the pairing code or the device's key.
    /// Returns nil for a device that asked to be forgotten.
    private func authenticate(
        _ hello: MobileHello,
        requiresExchange: Bool = false,
        nonce: Data
    ) async throws -> (
        device: MobileDevice?,
        welcome: MobileWelcome,
        sessionKeys: (send: SymmetricKey, receive: SymmetricKey)?
    ) {
        guard hello.version == MobileLink.protocolVersion else {
            throw Refusal(
                "iMCP on the Mac and on the iPhone or iPad use different versions. Update both, then try again."
            )
        }
        if let pairing = hello.pairing {
            guard let pending = pendingPairing, pending.code.pairingID == pairing, pending.expires > Date() else {
                throw Refusal("This pairing code expired or was already used. Show a new code in iMCP+ Settings.")
            }
            let key = MobileLink.pairingKey(secret: pending.code.secret)
            guard let phone = hello.exchange,
                MobileLink.verify(
                    hello.proof,
                    key: key,
                    device: hello.device,
                    purpose: "pair:\(pairing)",
                    context: phone + nonce
                )
            else {
                throw Refusal("The pairing code doesn't match. Scan the code in iMCP+ Settings again.")
            }
            // Derive the device key from a key exchange, so it never crosses the network.
            let exchange = Curve25519.KeyAgreement.PrivateKey()
            let mac = exchange.publicKey.rawRepresentation
            let deviceKey: SymmetricKey
            let sessionKeys: (send: SymmetricKey, receive: SymmetricKey)?
            do {
                deviceKey = try MobileKeyExchange.deviceKey(
                    privateKey: exchange,
                    peer: phone,
                    pairingKey: key,
                    device: hello.device,
                    phone: phone,
                    mac: mac
                )
                sessionKeys =
                    requiresExchange
                    ? try MobileKeyExchange.sessionKeys(
                        privateKey: exchange,
                        peer: phone,
                        psk: key,
                        device: hello.device,
                        phone: phone,
                        mac: mac,
                        role: .mac
                    )
                    : nil
            } catch {
                throw Refusal("The device sent an invalid pairing key. Scan the code in iMCP+ Settings again.")
            }
            let device = MobileDevice(id: hello.device, name: hello.name, pairedAt: Date())
            try pairings.save(device, key: deviceKey)
            await endPairing()
            log.notice("Paired \(hello.name, privacy: .public)")
            let welcome = makeWelcome(
                ok: true,
                exchange: mac,
                proof: MobileKeyExchange.welcomeProof(
                    pairingKey: key,
                    pairingID: pairing,
                    device: hello.device,
                    phone: phone,
                    mac: mac
                )
            )
            return (device, welcome, sessionKeys)
        }

        let purpose = MobileLink.helloPurpose(revoke: hello.revoke == true, role: hello.role)
        let context: Data
        if requiresExchange {
            guard let phone = hello.exchange else {
                throw Refusal("The device didn't send an encryption key for this connection.")
            }
            context = phone + nonce
        } else {
            context = nonce
        }
        let key = pairings.key(for: hello.device)
        let device = pairings.devices().first(where: { $0.id == hello.device })
        guard let key, let device,
            MobileLink.verify(hello.proof, key: key, device: hello.device, purpose: purpose, context: context)
        else {
            // Which check failed, never the key or the proof, so a refusal can be told apart in the log.
            let reason =
                device == nil
                ? "no paired device with that id (\(pairings.devices().count) paired)"
                : key == nil ? "no key for the paired device" : "the proof didn't match (purpose \(purpose))"
            log.notice(
                "Refused \(hello.role == .client ? "a tool" : "a sync", privacy: .public) connection from \(hello.name, privacy: .public): \(reason, privacy: .public)"
            )
            throw Refusal("This device isn't paired with this Mac. Pair it again from iMCP+ Settings.")
        }

        var macExchange: Data?
        var welcomeProof: String?
        var sessionKeys: (send: SymmetricKey, receive: SymmetricKey)?
        if requiresExchange, let phone = hello.exchange {
            let exchange = Curve25519.KeyAgreement.PrivateKey()
            let mac = exchange.publicKey.rawRepresentation
            do {
                sessionKeys = try MobileKeyExchange.sessionKeys(
                    privateKey: exchange,
                    peer: phone,
                    psk: key,
                    device: hello.device,
                    phone: phone,
                    mac: mac,
                    role: .mac
                )
            } catch {
                throw Refusal("The device sent an invalid connection key.")
            }
            macExchange = mac
            welcomeProof = MobileLink.proof(
                key: key,
                device: hello.device,
                purpose: "welcome:\(purpose)",
                context: phone + mac
            )
        }

        if hello.revoke == true {
            await unpair(hello.device)
            log.notice("\(hello.name, privacy: .public) removed its pairing")
            return (nil, makeWelcome(ok: true, exchange: macExchange, proof: welcomeProof), sessionKeys)
        }
        return (device, makeWelcome(ok: true, exchange: macExchange, proof: welcomeProof), sessionKeys)
    }

    private func accept(_ connection: NWConnection) async {
        let remoteLoopbackPort: UInt16? = {
            if case .hostPort(let host, let remotePort) = connection.endpoint,
                host == .ipv4(.loopback)
            {
                return remotePort.rawValue
            }
            return nil
        }()
        let channel = MobileChannel(connection: connection)
        do {
            try await channel.open()
            let challenge = MobileNonce.fresh()
            try await channel.write(challenge)
            let hello = try await channel.read(MobileHello.self)
            let (device, welcome, _) = try await authenticate(hello, nonce: challenge.data)
            try await channel.write(welcome)
            guard let device else {
                await channel.disconnect()
                return
            }
            // Check after handshake so `acceptTailnetConnection` has finished inserting its local port.
            let transportMode: MobileTransportMode =
                if let remoteLoopbackPort, bridgedLoopbackPorts.remove(remoteLoopbackPort) != nil {
                    .tailscaleVPN
                } else {
                    .localOnly
                }
            if hello.role == .client {
                await serveToolClient(device: device, channel: channel, transportMode: transportMode)
            } else {
                try await connectPeer(device: device, channel: channel, transportMode: transportMode)
            }
        } catch let refusal as Refusal {
            lastPairingError = refusal.message
            log.error("Refused a mobile connection: \(refusal.message, privacy: .public)")
            try? await channel.write(MobileWelcome(ok: false, error: refusal.message))
            await channel.disconnect()
        } catch {
            log.error("A mobile connection failed: \(error.localizedDescription, privacy: .public)")
            await channel.disconnect()
        }
    }

    private func acceptLoopbackWebSocket(_ connection: NWConnection) async {
        let stream = MobileNWByteStream(connection: connection)
        do {
            try await stream.open(timeout: .seconds(15))
            let leftover = try await MobileWebSocketHandshake.accept(from: stream)
            let wire = MobileServerWebSocketWire(stream: stream, initialBuffer: leftover)
            await acceptWebSocket(wire, transportMode: .cloudflare)
        } catch {
            log.error("Cloudflare WebSocket upgrade failed: \(error.localizedDescription, privacy: .public)")
            await stream.close()
        }
    }

    /// Accepts an upgraded WebSocket wire (from Tailscale Funnel or Cloudflare Tunnel).
    func acceptWebSocket(_ wire: any MobileFrameWire, transportMode: MobileTransportMode) async {
        do {
            let challenge = MobileNonce.fresh()
            try await wire.sendFrame(try MobileCoding.encoder.encode(challenge))
            let helloFrame = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    guard let frame = try await wire.receiveFrame() else {
                        throw MobileError("The WebSocket closed before sending hello.")
                    }
                    return frame
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    await wire.close()
                    throw MobileError("The phone didn't send its hello in time.")
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            let hello = try MobileCoding.decoder.decode(MobileHello.self, from: helloFrame)
            let (device, welcome, keys) = try await authenticate(
                hello,
                requiresExchange: true,
                nonce: challenge.data
            )
            try await wire.sendFrame(try MobileCoding.encoder.encode(welcome))
            guard let device, let keys else {
                await wire.close()
                return
            }
            await wire.peerAuthenticated()
            let channel = MobileEncryptedChannel(
                wire: wire,
                sendKey: keys.send,
                receiveKey: keys.receive,
                role: .mac
            )
            // A Siri tool call from the phone arrives here the same way its sync connection
            // does, so the tunnels serve tools too; it must not become the sync link.
            if hello.role == .client {
                await serveToolClient(device: device, channel: channel, transportMode: transportMode)
            } else {
                try await connectPeer(device: device, channel: channel, transportMode: transportMode)
            }
        } catch let refusal as Refusal {
            lastPairingError = refusal.message
            log.error("Refused a WebSocket mobile connection: \(refusal.message, privacy: .public)")
            if let data = try? MobileCoding.encoder.encode(MobileWelcome(ok: false, error: refusal.message)) {
                try? await wire.sendFrame(data)
            }
            await wire.close()
        } catch {
            log.error("A WebSocket mobile connection failed: \(error.localizedDescription, privacy: .public)")
            await wire.close()
        }
    }

    /// Bridges an authenticated Tailscale VPN TCP connection to the local TLS-PSK listener.
    func acceptTailnetConnection(_ stream: any MobileByteStream) async {
        if listener == nil {
            try? await updateListener()
        }
        guard let targetPort = listeningPort, let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
            await stream.close()
            return
        }
        let parameters = NWParameters.tcp
        let loopback = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: nwPort), using: parameters)
        let loopbackStream = MobileNWByteStream(connection: loopback)
        var registeredLocalPort: UInt16?
        defer {
            if let registeredLocalPort {
                bridgedLoopbackPorts.remove(registeredLocalPort)
            }
        }
        do {
            try await loopbackStream.open(timeout: .seconds(10))
            if case .hostPort(_, let localPort) = loopback.currentPath?.localEndpoint {
                registeredLocalPort = localPort.rawValue
                bridgedLoopbackPorts.insert(localPort.rawValue)
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            let data = try await stream.receive(timeout: .seconds(180))
                            guard !data.isEmpty else { break }
                            try await loopbackStream.send(data, timeout: .seconds(30))
                        } catch {
                            break
                        }
                    }
                    await loopbackStream.close()
                }
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            let data = try await loopbackStream.receive(timeout: .seconds(180))
                            guard !data.isEmpty else { break }
                            try await stream.send(data, timeout: .seconds(30))
                        } catch {
                            break
                        }
                    }
                    await stream.close()
                }
                await group.next()
                group.cancelAll()
            }
        } catch {
            log.error("Tailscale mobile bridge failed: \(error.localizedDescription, privacy: .public)")
        }
        await stream.close()
        await loopbackStream.close()
    }

    /// Makes the server for a paired phone that dialed in as an MCP client to run its Siri
    /// tool calls. ServerController sets this at launch with the handlers its other clients
    /// get, so the phone's calls pass the same settings gates and activity log.
    /// Until then the server answers nothing.
    private var macToolServerProvider: @Sendable (MobileDevice) async -> MCP.Server = { _ in
        MCP.Server(name: MobileLink.serverName, version: "0")
    }

    /// The client-role connections open for each paired device, so unpairing can end them.
    private var toolSessions: [String: [UUID: any MobileTransportChannel]] = [:]
    /// The most client-role connections one device may hold open at once.
    static let maximumToolSessionsPerDevice = 4
    /// The longest a client-role connection stays open. A Siri call takes under a minute,
    /// so this only ends connections that went quiet without closing.
    static let toolSessionLimit: Duration = .seconds(120)

    func setMacToolServerProvider(_ provider: @escaping @Sendable (MobileDevice) async -> MCP.Server) {
        macToolServerProvider = provider
    }

    /// Serves the Mac's tools to a paired phone that dialed in as an MCP client,
    /// on the server ServerController makes for it (the LAN complement to the HTTP path).
    private func serveMacTools(
        device: MobileDevice,
        channel: any MobileTransportChannel,
        transportMode: MobileTransportMode
    ) async throws {
        guard (toolSessions[device.id]?.count ?? 0) < Self.maximumToolSessionsPerDevice else {
            log.error("Refused a tool connection from \(device.name, privacy: .public): too many open")
            return
        }
        let id = UUID()
        toolSessions[device.id, default: [:]][id] = channel
        defer {
            toolSessions[device.id]?[id] = nil
            if toolSessions[device.id]?.isEmpty == true {
                toolSessions.removeValue(forKey: device.id)
            }
        }

        let provider = macToolServerProvider
        let server = await provider(device)
        // Unpaired while the server was being made.
        guard toolSessions[device.id]?[id] != nil else { return }
        log.notice(
            "Serving Mac tools to \(device.name, privacy: .public) via \(transportMode.shortLabel, privacy: .public)"
        )
        try await server.start(transport: channel)
        let limit = Self.toolSessionLimit
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await server.waitUntilCompleted() }
            group.addTask {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await channel.disconnect()
            }
            await group.next()
            group.cancelAll()
        }
        await server.stop()
    }

    /// The key a paired device signs with, or nil once it is unpaired.
    func pairingKey(for device: String) -> SymmetricKey? {
        pairings.key(for: device)
    }

    /// Ends every client-role connection a device holds.
    private func closeToolSessions(for device: String) async {
        guard let channels = toolSessions.removeValue(forKey: device) else { return }
        for channel in channels.values { await channel.disconnect() }
    }

    /// Runs a client-role connection to its end. The phone closes it once it has its
    /// answer or its intent is cancelled, so the end of a connection isn't a failure to report.
    private func serveToolClient(
        device: MobileDevice,
        channel: any MobileTransportChannel,
        transportMode: MobileTransportMode
    ) async {
        do {
            try await serveMacTools(device: device, channel: channel, transportMode: transportMode)
        } catch is CancellationError {
        } catch {
            log.notice(
                "Stopped serving Mac tools to \(device.name, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
        await channel.disconnect()
    }

    private func connectPeer(
        device: MobileDevice,
        channel: any MobileTransportChannel,
        transportMode: MobileTransportMode
    ) async throws {
        do {
            let client = MCP.Client(name: "iMCP", version: Bundle.main.shortVersionString ?? "unknown")
            let result = try await client.connect(transport: channel)
            guard result.serverInfo.name == MobileLink.serverName else {
                throw MobileError("The connected app isn't iMCP+ for iOS.")
            }
            let link = MobileRemoteLink(
                device: device,
                client: client,
                channel: channel,
                transportMode: transportMode
            )
            await channel.setCloseHandler { [weak self] in
                await self?.detach(link)
                // Disconnecting the client fails its pending requests and stops its receive loop.
                await link.close()
            }
            if await attach(link) {
                log.notice(
                    "\(device.name, privacy: .public) connected via \(transportMode.shortLabel, privacy: .public)"
                )
            } else {
                log.notice(
                    "\(device.name, privacy: .public) opened a second connection via \(transportMode.shortLabel, privacy: .public); kept the live one"
                )
            }
        } catch {
            await channel.disconnect()
            throw error
        }
    }

    // MARK: - Links

    /// Makes `link` the connection that calls go to, replacing any other.
    ///
    /// A second connection from the device that already has a live one
    /// (the phone dials from two places, or a Tailscale and a Local Network path race)
    /// doesn't replace it while it still answers a quick status call,
    /// because replacing it would cancel the sync in progress and start the same fight again.
    /// A link that doesn't answer is stale, so the new one replaces it.
    /// Returns whether `link` is now the connection; if not, it has been closed.
    @discardableResult
    func attach(_ link: any MobilePeerLink) async -> Bool {
        if let current = self.link, current !== link, current.device.id == link.device.id,
            await current.answers(within: livenessTimeout), self.link === current
        {
            await link.close()
            return false
        }
        // The device may have been unpaired while the status call ran.
        // Don't install a link for a device that was just forgotten.
        // Authentication and the handshake that precede attach also take time,
        // so check at the moment of installing, whether or not a link was live.
        guard pairings.key(for: link.device.id) != nil else {
            await link.close()
            return false
        }
        let previous = self.link
        self.link = link
        if let previous, previous !== link { Task { await previous.close() } }
        syncTask?.cancel()
        syncTask = Task { [weak self] in await self?.syncLoop(link) }
        return true
    }

    func detach(_ link: any MobilePeerLink) {
        guard self.link === link else { return }
        self.link = nil
        syncTask?.cancel()
        syncTask = nil
        log.notice("The iPhone or iPad disconnected")
    }

    /// Closes the current connection. The phone reconnects when it can.
    func disconnect() async {
        guard let current = link else { return }
        detach(current)
        await current.close()
    }

    /// Waits for `device` to reconnect.
    /// A connection from another paired device doesn't count,
    /// so a retried call never reaches a device that the caller didn't choose.
    private func waitForLink(to device: MobileDevice) async -> (any MobilePeerLink)? {
        let deadline = ContinuousClock.now.advanced(by: reconnectGrace)
        while ContinuousClock.now < deadline {
            if let link, link.device.id == device.id { return link }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let link, link.device.id == device.id else { return nil }
        return link
    }

    // MARK: - Sync

    /// Asks the phone for its status and remembers it for answers from the cache.
    @discardableResult
    private func refreshPhoneStatus(_ link: any MobilePeerLink) async -> Value? {
        guard let text = try? await link.call(MobileTools.statusTool, [:]),
            let status = try? JSONDecoder().decode(Value.self, from: Data(text.utf8))
        else { return nil }
        let cache: MobileCache?
        do {
            cache = try openCache()
        } catch {
            log.error("Couldn't open the mobile cache: \(error.localizedDescription, privacy: .private)")
            cache = nil
        }
        let previous = await cache?.phoneStatus()
        do {
            try await cache?.setPhoneStatus(status)
        } catch {
            log.error(
                "Couldn't save the phone status to the mobile cache: \(error.localizedDescription, privacy: .private)"
            )
        }
        recordPhonePreferences(from: status, previous: previous)
        return status
    }

    /// Writes the synced preference for a domain the person toggled on the phone.
    ///
    /// The phone stamps each toggle and reports the stamp in its status, and
    /// the newest stamp wins: a copy older than the synced one is never
    /// recorded over it, whatever Mac reads the phone next. A first sighting
    /// without a stamp proves nothing — writing the starting state (off, for
    /// a domain nobody has turned on yet) as a preference of false is what
    /// let an older mirror turn a domain back off on the phone after the
    /// person turned it on there. A phone too old to stamp its toggles still
    /// syncs, stamped when this Mac saw the change. Every domain syncs this
    /// way; the hub keeps the Macs' copies in agreement.
    private func recordPhonePreferences(from status: Value, previous: Value?) {
        let services = status.objectValue?["services"]?.objectValue ?? [:]
        let previousServices = previous?.objectValue?["services"]?.objectValue ?? [:]
        for domain in MobileDomain.allCases {
            guard let enabled = services[domain.rawValue]?.objectValue?["enabled"]?.boolValue else { continue }
            let wasEnabled = previousServices[domain.rawValue]?.objectValue?["enabled"]?.boolValue
            let stamped =
                services[domain.rawValue]?.objectValue?["enabled_at"]?.stringValue.flatMap(MobileArguments.parse)
            let recordedTime = defaults.object(forKey: domain.preferenceTimeKey) as? Date
            let time: Date
            if let stamped {
                if let recordedTime {
                    if stamped < recordedTime { continue }
                    if stamped == recordedTime,
                        (defaults.object(forKey: domain.preferenceKey) as? Bool) == enabled
                    {
                        continue
                    }
                }
                time = stamped
            } else {
                guard let wasEnabled, wasEnabled != enabled else { continue }
                time = Date()
            }
            defaults.set(time, forKey: domain.preferenceTimeKey)
            defaults.set(enabled, forKey: domain.preferenceKey)
        }
    }

    private func syncLoop(_ link: any MobilePeerLink) async {
        // pushConfiguration reads fresh phone status first, so calling it here covers both.
        await pushConfiguration(to: link)
        while !Task.isCancelled, self.link === link {
            // Activity first: it is small, and a long drain of queued batches
            // must not keep the phone's history empty if the connection is short.
            await syncActivity(link)
            await drain(link)
            try? await Task.sleep(for: pollInterval)
        }
    }

    // MARK: - Configuration

    /// Sends the current configuration to the connected phone, if there is one.
    func pushConfiguration() async {
        guard let link else { return }
        await pushConfiguration(to: link)
    }

    /// Calls `config_apply` on `link` and records the revision the phone says it holds.
    /// A phone from before configurations existed doesn't know the tool; that is not an error,
    /// because it still got the individual endpoints in its welcome.
    ///
    /// The phone's status is read first, every time: the configuration carries
    /// the synced domain preferences, and a push built from an older copy
    /// would turn a domain back off on the phone after the person turned it
    /// on there, or back on after they turned it off. Settings sync both
    /// ways, but the phone's own switch is the source each push reflects.
    func pushConfiguration(to link: any MobilePeerLink) async {
        await refreshPhoneStatus(link)
        let configuration = currentConfiguration
        do {
            let request = MobileConfigApplyRequest(configuration: configuration)
            let arguments = try JSONDecoder().decode(
                [String: Value].self,
                from: MobileCoding.encoder.encode(request)
            )
            let text = try await link.call(MobileConfigLink.applyTool, arguments)
            let response = try MobileCoding.decoder.decode(MobileConfigApplyResponse.self, from: Data(text.utf8))
            ledger.recordApplied(response.revision, for: link.device.id)
        } catch is MobileLinkLost {
            detach(link)
        } catch {
            log.debug("Configuration push skipped or failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Activity History

    private func openActivityStore() throws -> MobileActivityStore {
        if let activityStore { return activityStore }
        let store = try activityStoreOpener()
        self.activityStore = store
        return store
    }

    /// Records a tool call in the Mac's activity history and pushes it to the connected phone.
    func recordActivity(_ event: MobileActivityEvent) async {
        let store: MobileActivityStore
        do {
            store = try openActivityStore()
        } catch {
            log.error("Couldn't open the mobile activity store: \(error.localizedDescription, privacy: .private)")
            return
        }
        _ = await store.record(event)
        if let link {
            await syncActivity(link)
        }
    }

    func activityEvents() async -> [MobileActivityEvent] {
        let store: MobileActivityStore
        do {
            store = try openActivityStore()
        } catch {
            log.error("Couldn't open the mobile activity store: \(error.localizedDescription, privacy: .private)")
            return []
        }
        return await store.allEvents()
    }

    /// Pushes unsent activity events to `link` and records the phone's acknowledgement.
    func syncActivity(_ link: any MobilePeerLink) async {
        guard currentState.features.activityHistory else { return }
        // Open the store from disk: after a relaunch it holds events that no phone has received yet.
        let store: MobileActivityStore
        do {
            store = try openActivityStore()
        } catch {
            log.error("Couldn't open the mobile activity store: \(error.localizedDescription, privacy: .private)")
            return
        }
        if syncingActivity {
            needsActivitySync = true
            return
        }
        syncingActivity = true
        defer { syncingActivity = false }

        var activeLink: (any MobilePeerLink)? = link
        repeat {
            needsActivitySync = false
            while let current = activeLink, self.link === current {
                let pending = await store.pendingEvents(for: current.device.id)
                guard !pending.isEmpty else { break }
                do {
                    let request = MobileActivitySyncRequest(events: pending)
                    let arguments = try JSONDecoder().decode(
                        [String: Value].self,
                        from: MobileCoding.encoder.encode(request)
                    )
                    let text = try await current.call(MobileActivityLink.syncTool, arguments)
                    let response = try MobileCoding.decoder.decode(
                        MobileActivitySyncResponse.self,
                        from: Data(text.utf8)
                    )
                    let previousAcked = await store.ackedSequence(for: current.device.id)
                    let acked = response.ackedSequence > 0 ? response.ackedSequence : (pending.last?.sequence ?? 0)
                    guard acked > previousAcked else { return }
                    await store.acknowledge(acked, for: current.device.id)
                } catch is MobileLinkLost {
                    detach(current)
                    break
                } catch {
                    log.debug("Activity sync skipped or failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
            }
            activeLink = self.link
        } while needsActivitySync && activeLink != nil
    }

    /// Pulls queued batches from the phone, applies each to the cache,
    /// and acknowledges it so that the phone can drop it.
    private func drain(_ link: any MobilePeerLink) async {
        guard !draining else {
            needsDrain = true
            return
        }
        draining = true
        defer { draining = false }
        var activeLink: (any MobilePeerLink)? = link
        repeat {
            needsDrain = false
            guard let current = activeLink, self.link === current else { break }
            do {
                let cache = try openCache()
                var cacheID = try await cache.cacheID()
                for _ in 0 ..< 1_000 {
                    guard self.link === current else { break }
                    let text = try await current.call(MobileLink.pullTool, ["cache": .string(cacheID)])
                    let batch = try MobileCoding.decoder.decode(MobileBatch.self, from: Data(text.utf8))
                    guard batch.sequence > 0 else { break }
                    // The cache can be deleted while the pull is in flight.
                    // Don't apply or acknowledge a batch for the old copy;
                    // pull again with the new ID so that the phone sends everything.
                    guard try await cache.apply(batch, cacheID: cacheID) else {
                        cacheID = try await cache.cacheID()
                        continue
                    }
                    _ = try await current.call(MobileLink.ackTool, ["sequence": .int(Int(batch.sequence))])
                    guard batch.hasMore else { break }
                }
            } catch is MobileLinkLost {
                detach(current)
            } catch {
                // A newer connection or a disconnect cancels the sync; that isn't a failure.
                if error is CancellationError || Task.isCancelled {
                    log.debug("Mobile sync cancelled")
                } else {
                    log.error("Mobile sync failed: \(error.localizedDescription, privacy: .public)")
                }
                break
            }
            activeLink = self.link
        } while needsDrain && activeLink != nil
    }

    // MARK: - Approvals

    /// Whether `device` is paired with this Mac.
    nonisolated func isPaired(_ device: String) -> Bool {
        pairings.devices().contains { $0.id == device }
    }

    /// Whether any iPhone or iPad is paired with this Mac.
    nonisolated var hasPairedDevice: Bool { !pairings.devices().isEmpty }

    /// Sends the Mac's open approvals to the connected phone and returns the answers it holds.
    /// The device ID comes from the phone's authenticated connection.
    /// Returns nil when no phone is connected or it doesn't answer.
    func syncApprovals(
        pending: [RemoteApprovalRequest],
        ack: [String]
    ) async -> (device: String, answers: [RemoteApprovalAnswer])? {
        guard let link else { return nil }
        do {
            let request = RemoteApprovalSyncRequest(pending: pending, ack: ack)
            let arguments = try JSONDecoder().decode(
                [String: Value].self,
                from: MobileCoding.encoder.encode(request)
            )
            let text = try await link.call(RemoteApprovalLink.syncTool, arguments)
            let response = try MobileCoding.decoder.decode(RemoteApprovalSyncResponse.self, from: Data(text.utf8))
            return (link.device.id, response.answers)
        } catch is MobileLinkLost {
            detach(link)
            return nil
        } catch {
            log.error("Approval sync failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - MobileBackend

    func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        guard let definition = MobileTools.all(backend: self).first(where: { $0.name == tool }) else {
            throw MobileError("Unknown mobile tool: \(tool)")
        }
        try ToolInput.validate(input, schema: definition.inputSchema)
        if tool == "alarms_create" { try MobileTools.checkAlarmSchedule(input) }
        if listener == nil, advertise { try? await start() }
        if tool == MobileTools.statusTool { return try await status() }
        guard let link else { return try await cached(tool, MobileArguments(input)) }
        return try await live(
            tool,
            input,
            readOnly: definition.annotations.readOnlyHint == true,
            idempotent: definition.annotations.idempotentHint == true,
            link: link
        )
    }

    /// Sends a call to the phone.
    /// After a lost connection, a call is sent again only if repeating it is safe:
    /// reads, idempotent tools, and alarm changes that carry an ID the phone deduplicates.
    /// A lost read that can't be retried answers from the cache; a lost write that can't be
    /// retried safely may already have completed on the phone, so it is reported, not repeated.
    private func live(
        _ tool: String,
        _ input: [String: Value],
        readOnly: Bool,
        idempotent: Bool,
        link: any MobilePeerLink
    ) async throws -> Value {
        var input = input
        if tool == "alarms_create" || tool == "timers_create", input["id"] == nil {
            input["id"] = .string(UUID().uuidString)
        }
        do {
            return try await send(tool, input, readOnly: readOnly, to: link)
        } catch is MobileLinkLost {
            detach(link)
        } catch let error as MobileError where readOnly && error.message.contains(MobileTools.lockedMessage) {
            return try await cached(
                tool,
                MobileArguments(input),
                note: "The iPhone or iPad is locked, so HealthKit can't be read live."
            )
        }
        let retrySafe =
            readOnly || idempotent || tool == "alarms_create" || tool == "timers_create" || tool == "alarms_cancel"
        if retrySafe, let next = await waitForLink(to: link.device) {
            do {
                return try await send(tool, input, readOnly: readOnly, to: next)
            } catch is MobileLinkLost {
                detach(next)
            } catch let error as MobileError where readOnly && error.message.contains(MobileTools.lockedMessage) {
                return try await cached(
                    tool,
                    MobileArguments(input),
                    note: "The iPhone or iPad is locked, so HealthKit can't be read live."
                )
            }
        }
        if readOnly { return try await cached(tool, MobileArguments(input)) }
        if tool == "alarms_cancel" {
            throw MobileError(
                "The connection to the iPhone or iPad was lost before it answered, so the alarm may already be cancelled. Retrying is safe."
            )
        }
        let id = input["id"]?.stringValue ?? ""
        if tool == "alarms_create" || tool == "timers_create" {
            throw MobileError(
                "The connection to the iPhone or iPad was lost before it answered, so the alarm may exist. Check alarms_list after it reconnects. Retrying with id \(id) is safe: it won't create a second alarm."
            )
        }
        throw MobileError(
            "\(tool): connection lost before answer, change may have completed on iPhone/iPad, check before retrying."
        )
    }

    private func send(
        _ tool: String,
        _ input: [String: Value],
        readOnly: Bool,
        to link: any MobilePeerLink
    ) async throws -> Value {
        let text = try await link.call(tool, input)
        if !readOnly { Task { await self.drain(link) } }
        do {
            return try JSONDecoder().decode(Value.self, from: Data(text.utf8))
        } catch {
            throw MobileError("The iPhone or iPad returned invalid JSON: \(error.localizedDescription)")
        }
    }

    // MARK: - Routed tools

    /// The phone's last reported status, from the cache.
    private func cachedPhoneStatus() async -> Value? {
        let cache: MobileCache
        do {
            cache = try openCache()
        } catch {
            log.error("Couldn't open the mobile cache: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        return await cache.phoneStatus()
    }

    /// Whether the phone says `domain` is on. With no cached status and a connection,
    /// the phone is asked first and the cache is read again.
    private func phoneDomainEnabled(_ domain: MobileDomain) async -> Bool {
        func enabled(_ status: Value?) -> Bool {
            status?.objectValue?["services"]?.objectValue?[domain.rawValue]?.objectValue?["enabled"] == .bool(true)
        }
        if let status = await cachedPhoneStatus() { return enabled(status) }
        if let link {
            _ = await refreshPhoneStatus(link)
            return enabled(await cachedPhoneStatus())
        }
        return false
    }

    /// The last location fix the phone sent, for `location_current` while it is away.
    private func cachedLocationPayload() async -> Value? {
        let cache: MobileCache
        do {
            cache = try openCache()
        } catch {
            log.error("Couldn't open the mobile cache: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        let rows: [MobileCache.Row]
        do {
            rows = try await cache.records(.locationFix, limit: 1)
        } catch {
            log.error("Couldn't read the cached location fix: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        return rows.first?.payload
    }

    /// Whether the synced server order puts the iOS app ahead of this Mac. With no order
    /// or no hub identity here, the phone stays preferred as it was before ordering.
    private func isPhonePreferredOverThisMac() -> Bool {
        let order = defaults.stringArray(forKey: SyncedSettings.serverOrderKey) ?? []
        guard !order.isEmpty, let node = HubIdentity.joined(defaults: defaults)?.node else { return true }
        let iosRank = order.firstIndex(of: "ios") ?? order.count
        let selfRank = order.firstIndex(of: node) ?? Int.max
        return iosRank < selfRank
    }

    /// Whether the owner paused the iOS app as a serving source in the hub arrangement.
    private func isPhoneSourcePaused() -> Bool {
        (defaults.stringArray(forKey: Self.sourcePausedKey) ?? []).contains("ios")
    }

    /// The proxy for a tool the phone serves instead of this Mac, or nil when the Mac's own tool
    /// should run: the phone doesn't report the tool's domain on, or (except for a cached
    /// location fix) the iPhone or iPad isn't connected.
    func routedTool(_ matched: Tool) async -> Tool? {
        guard MobileTools.isRouted(matched.name), let domain = MobileTools.domain(of: matched.name) else {
            return nil
        }
        guard await phoneDomainEnabled(domain) else { return nil }
        // The owner's server order decides between this Mac and the phone for the routed
        // tools. location_current stays with the phone: its fix is where the person is,
        // and this Mac's is not. A paused iOS source is never called live.
        if matched.name != "location_current", !isPhonePreferredOverThisMac() { return nil }
        if link != nil, isPhoneSourcePaused() { return nil }
        if link != nil {
            return Tool(
                name: matched.name,
                description: matched.description,
                inputSchema: matched.inputSchema,
                rawInputSchema: matched.rawInputSchema,
                annotations: matched.annotations,
                meta: matched.meta
            ) { input in
                try await self.sendRouted(matched, input)
            }
        }
        if matched.name == "location_current", let payload = await cachedLocationPayload() {
            return Tool(
                name: matched.name,
                description: matched.description,
                inputSchema: matched.inputSchema,
                rawInputSchema: matched.rawInputSchema,
                annotations: matched.annotations,
                meta: matched.meta
            ) { _ in
                payload
            }
        }
        return nil
    }

    /// Sends a routed call to the phone and returns its answer as the phone's own tool would.
    ///
    /// A Home write is approved on this Mac first, with names read from the phone.
    /// After a lost connection a read, or a write the phone can repeat safely, is sent once more
    /// to the same device if it reconnects in time; any other write is reported as possibly
    /// completed, because the phone may have made the change before the connection went.
    private func sendRouted(_ matched: Tool, _ input: [String: Value]) async throws -> Value {
        try ToolInput.validate(input, schema: matched.inputSchema)
        guard let domain = MobileTools.domain(of: matched.name) else {
            throw MobileError("Unknown mobile tool: \(matched.name)")
        }
        let readOnly = matched.annotations.readOnlyHint == true
        guard let link else {
            throw MobileError(
                "\(matched.name) needs iMCP+ to be open on the iPhone or iPad and connected to this Mac."
            )
        }
        if domain == .home && matched.isWrite {
            let names = await homeWriteNames(for: input, via: link)
            try await HomeService.shared.approveHomeWrite(tool: matched.name, input: input, names: names)
        }
        do {
            return try await send(matched.name, input, readOnly: readOnly, to: link)
        } catch is MobileLinkLost {
            detach(link)
        }
        let retryable = readOnly || matched.annotations.idempotentHint == true
        if retryable, let next = await waitForLink(to: link.device) {
            do {
                return try await send(matched.name, input, readOnly: readOnly, to: next)
            } catch is MobileLinkLost {
                detach(next)
            }
        }
        if readOnly {
            throw MobileError("\(matched.name): connection lost before answer.")
        }
        throw MobileError(
            "\(matched.name): connection lost before answer, change may have completed on iPhone/iPad, check before retrying."
        )
    }

    /// Names for what a Home write refers to by identifier, read live from the phone.
    /// A failure leaves the identifiers as they are.
    private func homeWriteNames(for input: [String: Value], via link: any MobilePeerLink) async -> [String: String] {
        guard !HomeConfirmation.identifiers(in: input).isEmpty else { return [:] }
        guard let homes = try? await send("homes_list", [:], readOnly: true, to: link),
            let homesList = homes.objectValue?["homes"]?.arrayValue
        else { return [:] }
        var names: [String: String] = [:]
        for home in homesList {
            guard let id = home.objectValue?["id"]?.stringValue,
                let export = try? await send("home_export", ["home": .string(id)], readOnly: true, to: link)
            else { continue }
            names.merge(HomeConfirmation.names(in: export)) { first, _ in first }
        }
        return names
    }

    /// The mobile domains the connected phone reports on, for the hub's routing.
    /// Reads the cached status rather than performing a live phone RPC so a slow
    /// or offline phone can never stall the 10-second hub heartbeat.
    func liveDomains() async -> [String] {
        guard link != nil, let status = await cachedPhoneStatus() else { return [] }
        return MobileDomain.allCases.filter {
            status.objectValue?["services"]?.objectValue?[$0.rawValue]?.objectValue?["enabled"] == .bool(true)
        }
        .map(\.rawValue)
    }

    // MARK: - Cache

    private func cached(_ tool: String, _ args: MobileArguments, note extra: String? = nil) async throws -> Value {
        guard let domain = MobileTools.domain(of: tool) else {
            throw MobileError("Unknown mobile tool: \(tool)")
        }
        let cache = try openCache()
        let start = try args.date("start")
        let end = try args.date("end")
        let limit = args.limit()
        var note: String?
        let rows: [MobileCache.Row]
        switch tool {
        case "health_fetch":
            let type = MobileTools.healthTypeName(try args.required("type"))
            rows = try await cache.records(
                .healthSample,
                key: type,
                start: start,
                end: end,
                limit: limit,
                ascending: args.bool("ascending") ?? false
            )
            if rows.isEmpty {
                note =
                    "\(MobileEnvelope.emptyHealthNote) The Mac keeps category samples, such as sleep, but not raw quantity samples, such as heart rate; use health_statistics for daily values."
            }
        case "health_statistics":
            let type = MobileTools.healthTypeName(try args.required("type"))
            let interval = args.string("interval") ?? "day"
            guard interval == "day" else {
                throw MobileError(
                    "The Mac keeps daily statistics only. Use interval day, or open iMCP+ on the iPhone or iPad for \(interval) buckets."
                )
            }
            rows = try await cache.records(
                .healthStatistic,
                key: type,
                start: start ?? (end ?? Date()).addingTimeInterval(-MobileTools.defaultStatisticsWindow),
                end: end,
                limit: 1000,
                ascending: true
            )
            if rows.isEmpty { note = MobileEnvelope.emptyHealthNote }
        case "workouts_fetch":
            rows = try await cache.records(
                .workout,
                key: args.string("activity_type").map(MobileTools.healthTypeName),
                start: start,
                end: end,
                limit: limit
            )
            if rows.isEmpty { note = MobileEnvelope.emptyHealthNote }
        case "clinical_records_fetch":
            rows = try await cache.records(
                .clinicalRecord,
                key: args.string("type"),
                start: start,
                end: end,
                limit: limit
            )
            if rows.isEmpty { note = MobileEnvelope.emptyHealthNote }
        case "alarms_list":
            rows = try await cache.records(.alarm, ascending: true)
        case "device_status":
            rows = try await cache.records(.deviceStatus, limit: 1)
        case "device_motion_activity":
            rows = try await cache.records(.motionActivity, start: start, end: end, limit: limit)
        case "device_location":
            rows = try await cache.records(.deviceLocationFix, limit: 1)
        default:
            throw MobileError(
                "\(tool) needs iMCP+ to be open on the iPhone or iPad and connected to this Mac."
            )
        }
        // The phone reports when a service can't run there, with a note that says why.
        let phone = await cache.phoneStatus()?.objectValue?["services"]?.objectValue?[domain.rawValue]?.objectValue
        let unavailable = phone?["available"] == .bool(false) ? phone?["note"]?.stringValue : nil
        return MobileEnvelope.make(
            domain: domain,
            source: .cache,
            syncedAt: await cache.syncedAt(domain),
            results: rows.map(\.payload),
            note: [unavailable, extra, note].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        )
    }

    // MARK: - Status

    private func status() async throws -> Value {
        let cache = try openCache()
        var services: [String: Value] = [:]
        for domain in MobileDomain.allCases {
            let syncedAt = await cache.syncedAt(domain)
            var count = 0
            for kind in MobileKind.allCases where kind.domain == domain {
                count += await cache.count(kind)
            }
            services[domain.rawValue] = .object([
                "synced_at": syncedAt.map { .string(MobileArguments.format($0)) } ?? .null,
                "stale": .bool(MobileEnvelope.isStale(domain, syncedAt: syncedAt, now: Date())),
                "cached_records": .int(count),
            ])
        }
        var object: [String: Value] = [
            "paired_devices": .array(pairings.devices().map { .string($0.name) }),
            "connected": .bool(link != nil),
            "services": .object(services),
        ]
        if let link {
            object["device"] = .string(link.device.name)
            // The phone reports its permissions and queue; an older or busy phone may not answer.
            if let phone = await refreshPhoneStatus(link) {
                object["phone"] = phone
            }
        }
        return .object(object)
    }
}

// MARK: - Pairings

/// An iPhone or iPad that the user paired with this Mac.
struct MobileDevice: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var pairedAt: Date
}

/// Numbers the configuration that the Mac offers and remembers what each phone applied.
///
/// The revision goes up by one whenever the offer's content changes,
/// and the last content is kept so a relaunch with the same settings keeps the same revision.
struct MobileConfigurationLedger: @unchecked Sendable {
    private static let log = Logger.service("mobile")

    let defaults: UserDefaults
    static let revisionKey = "mobileConfigRevision"
    static let contentKey = "mobileConfigContent"
    static let appliedKey = "mobileConfigApplied"

    var revision: Int { defaults.integer(forKey: Self.revisionKey) }

    func configuration(for state: MobileMacState) -> MobileConfiguration {
        let content: Data
        do {
            content = try MobileCoding.encoder.encode(MobileConfigurationBuilder.build(state, revision: 0))
        } catch {
            Self.log.error(
                "Couldn't encode the mobile configuration content: \(error.localizedDescription, privacy: .private)"
            )
            content = Data()
        }
        var revision = self.revision
        if revision < 1 || defaults.data(forKey: Self.contentKey) != content {
            revision += 1
            defaults.set(revision, forKey: Self.revisionKey)
            defaults.set(content, forKey: Self.contentKey)
        }
        return MobileConfigurationBuilder.build(state, revision: revision)
    }

    func appliedRevision(for device: String) -> Int? {
        (defaults.dictionary(forKey: Self.appliedKey) as? [String: Int])?[device]
    }

    func recordApplied(_ revision: Int, for device: String) {
        var applied = (defaults.dictionary(forKey: Self.appliedKey) as? [String: Int]) ?? [:]
        applied[device] = revision
        defaults.set(applied, forKey: Self.appliedKey)
    }

    func forget(_ device: String) {
        var applied = (defaults.dictionary(forKey: Self.appliedKey) as? [String: Int]) ?? [:]
        applied[device] = nil
        defaults.set(applied, forKey: Self.appliedKey)
    }
}

/// Where the Mac keeps paired devices and their keys.
protocol MobilePairingStore: AnyObject, Sendable {
    func devices() -> [MobileDevice]
    func key(for device: String) -> SymmetricKey?
    func save(_ device: MobileDevice, key: SymmetricKey) throws
    func remove(_ device: String)
}

/// Keeps the device list in user defaults and each device key in the Keychain.
final class MobileKeychainPairings: MobilePairingStore, @unchecked Sendable {
    private static let log = Logger.service("mobile")

    private let lock = NSLock()
    private let defaultsKey = "mobileDevices"

    func devices() -> [MobileDevice] {
        lock.withLock { load() }
    }

    func key(for device: String) -> SymmetricKey? {
        (try? MobileKeychain.read("device-\(device)")).flatMap { $0 }.map(SymmetricKey.init(data:))
    }

    func save(_ device: MobileDevice, key: SymmetricKey) throws {
        try MobileKeychain.write("device-\(device.id)", key.withUnsafeBytes { Data($0) })
        lock.withLock {
            var devices = load().filter { $0.id != device.id }
            devices.append(device)
            store(devices)
        }
    }

    func remove(_ device: String) {
        MobileKeychain.delete("device-\(device)")
        lock.withLock { store(load().filter { $0.id != device }) }
    }

    private func load() -> [MobileDevice] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
        do {
            return try JSONDecoder().decode([MobileDevice].self, from: data)
        } catch {
            Self.log.error(
                "Couldn't decode the paired mobile devices: \(error.localizedDescription, privacy: .private)"
            )
            return []
        }
    }

    private func store(_ devices: [MobileDevice]) {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(devices), forKey: defaultsKey)
        } catch {
            Self.log.error(
                "Couldn't encode the paired mobile devices: \(error.localizedDescription, privacy: .private)"
            )
            UserDefaults.standard.set(nil, forKey: defaultsKey)
        }
    }
}

// MARK: - Links

/// A connection to iMCP on an iPhone or iPad that the Mac can call tools on.
protocol MobilePeerLink: AnyObject, Sendable {
    var device: MobileDevice { get }
    var transportMode: MobileTransportMode { get }
    /// Calls a tool on the phone and returns its JSON text.
    /// Throws `MobileLinkLost` if the connection ends before the answer arrives.
    func call(_ tool: String, _ input: [String: Value]) async throws -> String
    func close() async
}

extension MobilePeerLink {
    var transportMode: MobileTransportMode { .localOnly }

    /// Whether the phone answers a status call within `timeout`.
    /// Any reply, even an error from the phone, means the connection is alive.
    ///
    /// The wait ends as soon as either the call or the timer finishes. A silent
    /// socket can't hold the result open: the call is abandoned when the timer
    /// wins, and its eventual result is discarded.
    func answers(within timeout: Duration) async -> Bool {
        let once = RaceOnce()
        let callTask = Task {
            let alive: Bool
            do {
                _ = try await self.call(MobileTools.statusTool, [:])
                alive = true
            } catch is MobileLinkLost {
                alive = false
            } catch is CancellationError {
                alive = false
            } catch {
                alive = true
            }
            once.finish(alive)
        }
        let timerTask = Task {
            try? await Task.sleep(for: timeout)
            once.finish(false)
        }
        let answer = await once.wait()
        callTask.cancel()
        timerTask.cancel()
        return answer
    }
}

/// Resumes the first caller with the first result; later results are ignored.
private final class RaceOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

struct MobileLinkLost: Error, CustomStringConvertible {
    var description: String { "The connection to the iPhone or iPad was lost." }
}

/// The MCP client side of a connection that the phone opened.
final class MobileRemoteLink: MobilePeerLink, @unchecked Sendable {
    let device: MobileDevice
    let transportMode: MobileTransportMode
    private let client: MCP.Client
    private let channel: any MobileTransportChannel
    /// Live HealthKit queries can take a while on a large store.
    private static let timeout: Duration = .seconds(90)

    init(
        device: MobileDevice,
        client: MCP.Client,
        channel: any MobileTransportChannel,
        transportMode: MobileTransportMode = .localOnly
    ) {
        self.device = device
        self.client = client
        self.channel = channel
        self.transportMode = transportMode
    }

    func call(_ tool: String, _ input: [String: Value]) async throws -> String {
        if await channel.isClosed { throw MobileLinkLost() }
        let client = self.client
        let channel = self.channel
        let (content, isError) = try await withThrowingTaskGroup(of: ([MCP.Tool.Content], Bool?).self) { group in
            group.addTask {
                do {
                    let result = try await client.callTool(name: tool, arguments: input)
                    return (result.content, result.isError)
                } catch {
                    if error is CancellationError { throw error }
                    if await channel.isClosed { throw MobileLinkLost() }
                    throw MobileError("The iPhone or iPad didn't answer: \(error.localizedDescription)")
                }
            }
            // The client doesn't fail pending calls when the connection closes,
            // and the group waits for the call, so disconnect the client as soon as the channel closes.
            group.addTask {
                await channel.waitUntilClosed()
                try Task.checkCancellation()
                await client.disconnect()
                throw MobileLinkLost()
            }
            group.addTask {
                try await Task.sleep(for: Self.timeout)
                await channel.disconnect()
                await client.disconnect()
                throw MobileLinkLost()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        let texts = content.compactMap { item -> String? in
            if case .text(let text, _, _) = item { return text }
            return nil
        }
        if isError == true {
            var message = texts.joined(separator: "\n")
            if message.hasPrefix("Error: ") { message.removeFirst("Error: ".count) }
            throw MobileError(message)
        }
        guard let text = texts.first else { throw MobileError("The iPhone or iPad returned no JSON text.") }
        return text
    }

    func close() async {
        await client.disconnect()
        await channel.disconnect()
    }
}

/// Resumes a continuation at most once, from any thread.
private final class ResumeOnce<T: Sendable, Failure: Error>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Failure>?

    init(_ continuation: CheckedContinuation<T, Failure>) { self.continuation = continuation }

    private func take() -> CheckedContinuation<T, Failure>? {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }
    }

    func resume(returning value: T) { take()?.resume(returning: value) }

    func resume(throwing error: Failure) { take()?.resume(throwing: error) }
}

/// Health data from the paired iPhone or iPad's HealthKit store.
struct HealthService: Service {
    static let shared = HealthService()
    var tools: [Tool] { return MobileTools.tools(for: .health, backend: MobileService.shared) }
    var isActivated: Bool { get async { await MobileService.shared.isStarted } }
    func activate() async throws { try await MobileService.shared.start() }
}

/// Battery, Focus, motion, and location from the paired iPhone or iPad.
struct DeviceService: Service {
    static let shared = DeviceService()
    var tools: [Tool] { return MobileTools.tools(for: .device, backend: MobileService.shared) }
    var isActivated: Bool { get async { await MobileService.shared.isStarted } }
    func activate() async throws { try await MobileService.shared.start() }
}

/// Alarms and timers that iMCP schedules with AlarmKit on the paired iPhone or iPad.
struct AlarmsService: Service {
    static let shared = AlarmsService()
    var tools: [Tool] { return MobileTools.tools(for: .alarms, backend: MobileService.shared) }
    var isActivated: Bool { get async { await MobileService.shared.isStarted } }
    func activate() async throws { try await MobileService.shared.start() }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
