import Foundation
import JSONSchema
import MCP
import OSLog

/// One of the frameworks that iMCP on iOS serves: HealthKit or AlarmKit.
protocol PhoneService: Sendable {
    var domain: MobileDomain { get }
    /// Answers a tool call with live data.
    func call(_ tool: String, _ args: MobileArguments) async throws -> Value
    /// Permissions and availability, for `mobile_status` and the app's screen.
    func status() async -> Value
    /// Asks for the permissions the service needs.
    func requestAuthorization() async throws
    /// Queues changes since the last sync, or everything after a reset.
    /// Every write passes `generation`, so a sync that a reset overtakes stops
    /// with `MobileOutbox.Superseded` instead of queuing changes from its stale anchors.
    func sync(into outbox: MobileOutbox, generation: Int) async throws
    /// Registers for background delivery of changes, if the framework offers it.
    func startBackgroundDelivery() async
    /// Stops background delivery when the user turns the service off.
    func stopBackgroundDelivery() async
}

extension MobileDomain {
    var title: String {
        switch self {
        case .health: return "Health"
        case .alarms: return "Alarms"
        case .device: return "Device"
        case .contacts: return "Contacts"
        case .location: return "Location"
        case .calendar: return "Calendar"
        case .reminders: return "Reminders"
        case .home: return "Home"
        }
    }

    /// What turning the service on shares, in the words the app shows.
    var disclosure: String {
        switch self {
        case .health:
            return
                "Sends the Health data you allow to iMCP+ on your Mac. Any AI app that you approve in iMCP+ can read it while Health is on in iMCP+."
        case .alarms:
            return
                "Lets AI apps that you approve in iMCP+ set alarms and timers on this device. They sound even in silent mode and Focus, and you can cancel them here."
        case .device:
            return
                "Sends this device's battery level, Focus status, motion activity, and location fixes to iMCP+ on your Mac, for the AI apps you approve there. Location asks for When In Use permission and is only read while iMCP+ is open here."
        case .contacts:
            return
                "Your Mac already has its own contacts. Turn this on so an AI app can reach this device's contacts if your Macs can't answer. AI apps you approve on your Mac can then search, create, and update them."
        case .location:
            return
                "Your Mac has its own location, but this device's is where you are, and iMCP+ on your Mac prefers it. Turn this on so an AI app can ask for this device's current location. The last fix is kept on your Mac for when this device is away."
        case .calendar:
            return
                "Your Mac already has its own calendars. Turn this on so an AI app can reach this device's calendars if your Macs can't answer. AI apps you approve on your Mac can then view and change events."
        case .reminders:
            return
                "Your Mac already has its own reminders. Turn this on so an AI app can reach this device's reminders if your Macs can't answer. AI apps you approve on your Mac can then view and change them."
        case .home:
            return
                "Your Mac can already control your homes. Turn this on so an AI app can control them from this device if your Macs can't answer. Changes made through your Mac are still confirmed there first."
        }
    }
}

/// Which services the user turned on in the app.
/// All of them start off.
enum PhoneSettings {
    static func isEnabled(_ domain: MobileDomain) -> Bool {
        MobileAppGroup.defaults.bool(forKey: "service.\(domain.rawValue)")
    }

    static func setEnabled(_ domain: MobileDomain, _ enabled: Bool, at stamp: Date? = nil) {
        MobileAppGroup.defaults.set(enabled, forKey: "service.\(domain.rawValue)")
        let recorded: Date
        if let stamp {
            recorded = stamp
        } else {
            let now = Date()
            if let previous = toggledAt(domain), previous >= now {
                // Keep local user toggles strictly newer than any remote stamp that arrived from a faster clock.
                recorded = previous.addingTimeInterval(0.001)
            } else {
                recorded = now
            }
        }
        MobileAppGroup.defaults.set(recorded, forKey: toggledAtKey(domain))
    }

    /// When the switch last changed here, or nil while it never has. The Macs
    /// sync this stamp beside the value, and the newest stamp wins, so a
    /// stale preference arriving later cannot undo this toggle.
    static func toggledAt(_ domain: MobileDomain) -> Date? {
        MobileAppGroup.defaults.object(forKey: toggledAtKey(domain)) as? Date
    }

    private static func toggledAtKey(_ domain: MobileDomain) -> String {
        "service.\(domain.rawValue).at"
    }

    static func lastSync(_ domain: MobileDomain) -> Date? {
        MobileAppGroup.defaults.object(forKey: "lastSync.\(domain.rawValue)") as? Date
    }

    static func setLastSync(_ domain: MobileDomain, _ date: Date) {
        MobileAppGroup.defaults.set(date, forKey: "lastSync.\(domain.rawValue)")
    }

    /// Whether this device has already asked iOS for Home access.
    /// HomeKit has no non-prompting static authorization check, so once the user has
    /// asked once (or already has Home enabled), loading `HMHomeManager` will not show
    /// a first-time consent prompt and can answer remote enablement and status checks.
    static var hasRequestedHomeAccess: Bool {
        get {
            MobileAppGroup.defaults.bool(forKey: "home.accessRequested") || isEnabled(.home)
        }
        set {
            MobileAppGroup.defaults.set(newValue, forKey: "home.accessRequested")
        }
    }
}

/// Serves the mobile tools on the iPhone or iPad.
actor PhoneBackend: MobileBackend {
    static let shared = PhoneBackend()

    private let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "backend")
    nonisolated let services: [MobileDomain: any PhoneService] = [
        .health: HealthPhoneService(),
        .alarms: AlarmsPhoneService(),
        .device: DevicePhoneService(),
        .contacts: ContactsPhoneService(),
        .location: LocationPhoneService(),
        .calendar: CalendarPhoneService(),
        .reminders: RemindersPhoneService(),
        .home: HomePhoneService(),
    ]
    private var outbox: MobileOutbox?
    /// Syncs in progress, and domains that changed again while one ran.
    private var running: [MobileDomain: Task<Void, Never>] = [:]
    private var dirty = Set<MobileDomain>()

    func openOutbox() throws -> MobileOutbox {
        if let outbox { return outbox }
        let outbox = try MobileOutbox.shared()
        self.outbox = outbox
        return outbox
    }

    /// The tools that the Mac can call: the shared tools and the sync tools.
    nonisolated var tools: [Tool] {
        MobileTools.all(backend: self) + [
            approvalTool,
            Tool(
                name: MobileConfigLink.applyTool,
                description: "Receive the Mac's connection configuration.",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(readOnlyHint: false, openWorldHint: false)
            ) { input in
                let request = try MobileCoding.decoder.decode(
                    MobileConfigApplyRequest.self,
                    from: JSONEncoder().encode(input)
                )
                let response = await MainActor.run { PhoneConnection.shared.applyConfiguration(request.configuration) }
                return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(response))
            },
            Tool(
                name: MobileActivityLink.syncTool,
                description: "Receive activity history events from the Mac.",
                inputSchema: .object(properties: [:], additionalProperties: true),
                annotations: .init(readOnlyHint: false, openWorldHint: false)
            ) { input in
                let request = try MobileCoding.decoder.decode(
                    MobileActivitySyncRequest.self,
                    from: JSONEncoder().encode(input)
                )
                let response = await BackgroundWork.run("Sync activity") {
                    await PhoneActivityStore.shared.sync(request)
                }
                return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(response))
            },
            Tool(
                name: MobileLink.pullTool,
                description: "Return the oldest queued batch of changes for the Mac's cache.",
                inputSchema: .object(
                    properties: ["cache": .string()],
                    required: ["cache"],
                    additionalProperties: false
                ),
                annotations: .init(readOnlyHint: false, openWorldHint: false)
            ) { input in
                try await self.pull(cacheID: input["cache"]?.stringValue ?? "")
            },
            Tool(
                name: MobileLink.ackTool,
                description: "Drop queued batches that the Mac has stored.",
                inputSchema: .object(
                    properties: ["sequence": .integer(minimum: 1)],
                    required: ["sequence"],
                    additionalProperties: false
                ),
                annotations: .init(readOnlyHint: false, openWorldHint: false)
            ) { input in
                try await self.ack(Int64(input["sequence"]?.intValue ?? 0))
            },
        ]
    }

    func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        if tool == MobileTools.statusTool { return await status() }
        guard let domain = MobileTools.domain(of: tool), let service = services[domain] else {
            throw MobileError("Unknown tool: \(tool)")
        }
        guard PhoneSettings.isEnabled(domain) else {
            throw MobileError(
                "\(domain.title) is off in iMCP+ on the iPhone or iPad. Turn it on there to use \(tool)."
            )
        }
        return try await service.call(tool, MobileArguments(input))
    }

    // MARK: - Sync

    private func pull(cacheID: String) async throws -> Value {
        let outbox = try openOutbox()
        let pull = try await BackgroundWork.attempt("Queue changes for the Mac") {
            try await outbox.pull(cacheID: cacheID)
        }
        if pull.reset {
            log.notice("The Mac's cache changed; sending all data again")
            Task { await self.syncAll() }
        }
        return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(pull.batch))
    }

    private func ack(_ sequence: Int64) async throws -> Value {
        let outbox = try openOutbox()
        try await BackgroundWork.attempt("Acknowledge changes") { try await outbox.ack(sequence) }
        return ["ok": true]
    }

    /// Queues changes from every service that is on.
    func syncAll() async {
        for domain in MobileDomain.allCases where PhoneSettings.isEnabled(domain) {
            await sync(domain)
        }
    }

    /// Queues one service's changes.
    /// Calls that arrive while its sync runs wait for one more run instead of starting another,
    /// so a burst of HealthKit wakes reads each anchor once.
    func sync(_ domain: MobileDomain) async {
        guard PhoneSettings.isEnabled(domain), let service = services[domain] else { return }
        if let task = running[domain] {
            dirty.insert(domain)
            await task.value
            return
        }
        let task = Task {
            repeat {
                dirty.remove(domain)
                await run(service)
            } while dirty.contains(domain)
            running[domain] = nil
        }
        running[domain] = task
        await task.value
    }

    private func run(_ service: any PhoneService) async {
        guard let outbox = try? openOutbox() else { return }
        do {
            let generation = await outbox.generation
            // Every sync path (foreground, HealthKit wake, background refresh) passes through here.
            try await BackgroundWork.attempt("Sync \(service.domain.title)") {
                try await service.sync(into: outbox, generation: generation)
            }
            PhoneSettings.setLastSync(service.domain, Date())
        } catch is MobileOutbox.Superseded {
            // The Mac's cache was reset during this sync; start over from no anchors.
            dirty.insert(service.domain)
        } catch {
            log.error(
                "\(service.domain.title, privacy: .public) sync failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func startBackgroundDelivery() async {
        for domain in MobileDomain.allCases where PhoneSettings.isEnabled(domain) {
            await services[domain]?.startBackgroundDelivery()
        }
    }

    /// Turns a service on or off.
    /// Turning one off stops its background delivery but keeps what the Mac has;
    /// the user deletes that in iMCP on the Mac.
    func setEnabled(_ domain: MobileDomain, _ enabled: Bool, at stamp: Date? = nil) async throws {
        guard let service = services[domain] else { return }
        if enabled {
            try await service.requestAuthorization()
            PhoneSettings.setEnabled(domain, true, at: stamp)
            await service.startBackgroundDelivery()
            await sync(domain)
        } else {
            PhoneSettings.setEnabled(domain, false, at: stamp)
            await service.stopBackgroundDelivery()
        }
    }

    /// Applies the Mac's synced preferences for which domains are on. This runs
    /// only from `config_apply`, which the Mac sends after a fresh status read,
    /// so the preferences it carries match this phone's own switches. Turning
    /// a domain off needs no answer from iOS; turning one on happens only when
    /// iOS already allows it, so a configuration arriving in the background
    /// never puts up a permission prompt. The welcome on a new connection
    /// never applies them: it is built before the Mac has read this phone, so
    /// it can be stale in either direction.
    ///
    /// Each toggle carries the time it happened, on the phone and in the
    /// Macs' synced copy alike. Only a strictly newer stamp applies here, so
    /// a copy that left another Mac before the person's latest toggle on this
    /// phone is ignored; a configuration without stamps (an older Mac) never
    /// overrides a toggle this phone has recorded.
    func applyDomainPreferences(_ preferences: [String: Bool], times: [String: Date] = [:]) async {
        for domain in MobileDomain.allCases {
            guard let desired = preferences[domain.rawValue], desired != PhoneSettings.isEnabled(domain) else {
                continue
            }
            let localTime = PhoneSettings.toggledAt(domain)
            let incomingTime = times[domain.rawValue]
            if let incomingTime {
                if let localTime, incomingTime <= localTime { continue }
            } else if localTime != nil || !desired {
                // Never let an unstamped Mac overwrite a recorded local toggle or turn off an already-enabled domain.
                continue
            }
            if !desired {
                try? await setEnabled(domain, false, at: incomingTime)
            } else if await isAuthorizedForEnable(domain) {
                try? await setEnabled(domain, true, at: incomingTime)
            }
        }
    }

    /// Whether iOS already allows `domain` enough that turning it on asks for nothing new.
    private func isAuthorizedForEnable(_ domain: MobileDomain) async -> Bool {
        guard let service = services[domain], case .object(let details) = await service.status() else {
            return false
        }
        switch domain {
        case .health:
            return details["requested_groups"]?.arrayValue?.isEmpty == false
        case .device:
            // Avoid triggering a Location prompt while the app is in the background.
            return details["location_authorization"] != .string("notDetermined")
        case .alarms:
            return details["authorization"] == .string("authorized")
        case .home:
            if details["authorization"] == .string("authorized") { return true }
            if let home = service as? HomePhoneService {
                return await home.isAuthorizedIfPreviouslyRequested()
            }
            return false
        case .contacts:
            return details["authorization"] == .string("authorized")
                || details["authorization"] == .string("limited")
        case .calendar, .reminders:
            return details["authorization"] == .string("fullAccess")
        case .location:
            return details["authorized"] == .bool(true)
        }
    }

    var pendingBatches: Int {
        get async { (try? await openOutbox().pendingCount) ?? 0 }
    }

    // MARK: - Status

    func status() async -> Value {
        var services: [String: Value] = [:]
        for domain in MobileDomain.allCases {
            var object: [String: Value] = ["enabled": .bool(PhoneSettings.isEnabled(domain))]
            if let service = self.services[domain], case .object(let details) = await service.status() {
                object.merge(details) { _, new in new }
            }
            if let toggledAt = PhoneSettings.toggledAt(domain) {
                object["enabled_at"] = .string(MobileArguments.format(toggledAt))
            }
            if let date = PhoneSettings.lastSync(domain) {
                object["last_queued"] = .string(MobileArguments.format(date))
            }
            services[domain.rawValue] = .object(object)
        }
        return .object([
            "app_version": .string(Bundle.main.shortVersionString ?? "unknown"),
            "queued_batches": .int(await pendingBatches),
            "services": .object(services),
        ])
    }
}
