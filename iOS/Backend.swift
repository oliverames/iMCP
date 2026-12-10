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
                "Sends calls about this device's contacts to iMCP+ on your Mac. Any AI app that you approve in iMCP+ can search, create, and update contacts while Contacts is on in iMCP+."
        case .location:
            return
                "Lets AI apps that you approve in iMCP+ ask for this device's current location while Location is on in iMCP+. The last fix is kept on your Mac for when this device is away."
        case .calendar:
            return
                "Sends calls about this device's calendars to iMCP+ on your Mac. Any AI app that you approve in iMCP+ can view and change events while Calendar is on in iMCP+."
        case .reminders:
            return
                "Sends calls about this device's reminders to iMCP+ on your Mac. Any AI app that you approve in iMCP+ can view and change reminders while Reminders is on in iMCP+."
        case .home:
            return
                "Lets AI apps that you approve in iMCP+ control your homes from this device while Home is on in iMCP+. Changes are still confirmed on your Mac first."
        }
    }
}

/// Which services the user turned on in the app.
/// All of them start off.
enum PhoneSettings {
    static func isEnabled(_ domain: MobileDomain) -> Bool {
        MobileAppGroup.defaults.bool(forKey: "service.\(domain.rawValue)")
    }

    static func setEnabled(_ domain: MobileDomain, _ enabled: Bool) {
        MobileAppGroup.defaults.set(enabled, forKey: "service.\(domain.rawValue)")
    }

    static func lastSync(_ domain: MobileDomain) -> Date? {
        MobileAppGroup.defaults.object(forKey: "lastSync.\(domain.rawValue)") as? Date
    }

    static func setLastSync(_ domain: MobileDomain, _ date: Date) {
        MobileAppGroup.defaults.set(date, forKey: "lastSync.\(domain.rawValue)")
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
    func setEnabled(_ domain: MobileDomain, _ enabled: Bool) async throws {
        guard let service = services[domain] else { return }
        if enabled {
            try await service.requestAuthorization()
            PhoneSettings.setEnabled(domain, true)
            await service.startBackgroundDelivery()
            await sync(domain)
        } else {
            PhoneSettings.setEnabled(domain, false)
            await service.stopBackgroundDelivery()
        }
    }

    /// Applies the Mac's synced preferences for which domains are on. Turning a domain off
    /// needs no answer from iOS; turning one on happens only when iOS already allows it,
    /// so a configuration arriving in the background never puts up a permission prompt.
    func applyDomainPreferences(_ preferences: [String: Bool]) async {
        for domain in MobileDomain.allCases {
            guard let desired = preferences[domain.rawValue], desired != PhoneSettings.isEnabled(domain) else {
                continue
            }
            if !desired {
                try? await setEnabled(domain, false)
            } else if await isAuthorizedForEnable(domain) {
                try? await setEnabled(domain, true)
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
        case .alarms, .home:
            return details["authorization"] == .string("authorized")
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
