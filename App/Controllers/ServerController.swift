import AppKit
import Combine
import MCP
import OSLog
import Ontology
import SwiftUI
import SystemPackage
import UserNotifications

import struct Foundation.Data
import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

private let log = Logger.server

struct ServiceConfig: Identifiable {
    let id: String
    let name: String
    /// What clients can do with the service, as Settings describes it.
    let summary: String
    let iconName: String
    let color: Color
    let binding: Binding<Bool>

    /// The service, created the first time that something uses it.
    ///
    /// Creating a service can start it, as `LocationService` does when it has access,
    /// so a list of services, such as the Settings sidebar, doesn't create them.
    var service: any Service { makeService() }
    private let makeService: () -> any Service

    var isActivated: Bool {
        get async {
            await service.isActivated
        }
    }

    init<S: Service>(
        name: String,
        summary: String,
        iconName: String,
        color: Color,
        service: @autoclosure @escaping () -> S,
        binding: Binding<Bool>
    ) {
        self.id = String(describing: S.self)
        self.name = name
        self.summary = summary
        self.iconName = iconName
        self.color = color
        self.makeService = service
        self.binding = binding
    }
}

/// A service's name and tools, for lists of tools in Settings.
struct ToolGroup {
    let name: String
    let tools: [Tool]
}

enum ServiceRegistry {
    static let services: [any Service] = {
        var services: [any Service] = [
            AlarmsService.shared,
            CalendarService.shared,
            CaptureService.shared,
            ContactsService.shared,
            DeviceService.shared,
            FilesService.shared,
            HealthService.shared,
            HomeService.shared,
            LocationService.shared,
            MapsService.shared,
            MailService.shared,
            MessageService.shared,
            MusicService.shared,
            NotesService.shared,
            PhoneService.shared,
            PhotosService.shared,
            RemindersService.shared,
            SafariService.shared,
            ShortcutsService.shared,
            TerminalService.shared,
            UtilitiesService.shared,
            VoiceMemosService.shared,
        ]
        if VoicemailService.isSupported {
            services.append(VoicemailService.shared)
        }
        #if WEATHERKIT_AVAILABLE
            services.append(WeatherService.shared)
        #endif
        return services
    }()

    static func configureServices(
        alarmsEnabled: Binding<Bool>,
        calendarEnabled: Binding<Bool>,
        captureEnabled: Binding<Bool>,
        contactsEnabled: Binding<Bool>,
        deviceEnabled: Binding<Bool>,
        filesEnabled: Binding<Bool>,
        healthEnabled: Binding<Bool>,
        homeEnabled: Binding<Bool>,
        locationEnabled: Binding<Bool>,
        mapsEnabled: Binding<Bool>,
        mailEnabled: Binding<Bool>,
        messagesEnabled: Binding<Bool>,
        musicEnabled: Binding<Bool>,
        notesEnabled: Binding<Bool>,
        phoneEnabled: Binding<Bool>,
        photosEnabled: Binding<Bool>,
        remindersEnabled: Binding<Bool>,
        safariEnabled: Binding<Bool>,
        shortcutsEnabled: Binding<Bool>,
        terminalEnabled: Binding<Bool>,
        utilitiesEnabled: Binding<Bool>,
        voiceMemosEnabled: Binding<Bool>,
        voicemailEnabled: Binding<Bool>,
        weatherEnabled: Binding<Bool>
    ) -> [ServiceConfig] {
        var configs: [ServiceConfig] = [
            ServiceConfig(
                name: "Alarms",
                summary: "List and cancel alarms, and schedule alarms and timers on your iPhone or iPad.",
                iconName: "alarm.fill",
                color: .orange,
                service: AlarmsService.shared,
                binding: alarmsEnabled
            ),
            ServiceConfig(
                name: "Calendar",
                summary: "View, create, update, and delete calendar events.",
                iconName: "calendar",
                color: .red,
                service: CalendarService.shared,
                binding: calendarEnabled
            ),
            ServiceConfig(
                name: "Capture",
                summary: "Take pictures with the camera, record audio, and take screenshots.",
                iconName: "camera.on.rectangle.fill",
                color: .gray.mix(with: .black, by: 0.7),
                service: CaptureService.shared,
                binding: captureEnabled
            ),
            ServiceConfig(
                name: "Contacts",
                summary: "Look up your own contact card, and search, create, and update contacts.",
                iconName: "person.crop.square.filled.and.at.rectangle.fill",
                color: .brown,
                service: ContactsService.shared,
                binding: contactsEnabled
            ),
            ServiceConfig(
                name: "Device",
                summary: "Read battery, Focus, motion activity, and location from your iPhone or iPad.",
                iconName: "iphone",
                color: .yellow,
                service: DeviceService.shared,
                binding: deviceEnabled
            ),
            ServiceConfig(
                name: "Files",
                summary: "Read and search the folders that you share, and, if you allow it, change files in them.",
                iconName: "folder.fill",
                color: .teal,
                service: FilesService.shared,
                binding: filesEnabled
            ),
            ServiceConfig(
                name: "Health",
                summary: "Read health samples, statistics, workouts, and clinical records from your iPhone or iPad.",
                iconName: "heart.fill",
                color: .pink,
                service: HealthService.shared,
                binding: healthEnabled
            ),
            ServiceConfig(
                name: "Home",
                summary: "Control HomeKit accessories, scenes, and automations, and organize rooms and zones.",
                iconName: "house.fill",
                color: .orange,
                service: HomeService.shared,
                binding: homeEnabled
            ),
            ServiceConfig(
                name: "Location",
                summary: "Get your current location, and convert between addresses and coordinates.",
                iconName: "location.fill",
                color: .blue,
                service: LocationService.shared,
                binding: locationEnabled
            ),
            ServiceConfig(
                name: "Maps",
                summary: "Search for places, get directions and travel times, and generate map images.",
                iconName: "mappin.and.ellipse",
                color: .purple,
                service: MapsService.shared,
                binding: mapsEnabled
            ),
            ServiceConfig(
                name: "Mail",
                summary: "Search and read the mail stored on your Mac, and open new drafts in your email app.",
                iconName: "envelope.fill",
                color: .blue,
                service: MailService.shared,
                binding: mailEnabled
            ),
            ServiceConfig(
                name: "Messages",
                summary:
                    "Read, search, and export conversations with their reactions, replies, edits, polls, and attachments, and, if you allow it, send messages and files.",
                iconName: "message.fill",
                color: .green,
                service: MessageService.shared,
                binding: messagesEnabled
            ),
            ServiceConfig(
                name: "Music",
                summary: "See what's playing in Music, control playback, and search the Apple Music catalog.",
                iconName: "music.note",
                color: .black,
                service: MusicService.shared,
                binding: musicEnabled
            ),
            ServiceConfig(
                name: "Notes",
                summary: "Search notes by text, folder, or date, and read them as Markdown.",
                iconName: "note.text",
                color: .yellow,
                service: NotesService.shared,
                binding: notesEnabled
            ),
            ServiceConfig(
                name: "Phone",
                summary: "View the call history synced from your iPhone, and start calls with confirmation.",
                iconName: "phone.fill",
                color: .green,
                service: PhoneService.shared,
                binding: phoneEnabled
            ),
            ServiceConfig(
                name: "Photos",
                summary: "Find photos and videos by album, date, type, or place, and view them as images.",
                iconName: "photo.on.rectangle",
                color: .pink,
                service: PhotosService.shared,
                binding: photosEnabled
            ),
            ServiceConfig(
                name: "Reminders",
                summary: "View, create, update, and delete reminders and reminder lists.",
                iconName: "list.bullet",
                color: .orange,
                service: RemindersService.shared,
                binding: remindersEnabled
            ),
            ServiceConfig(
                name: "Safari",
                summary:
                    "See your tabs here and on your other devices, and search bookmarks, the Reading List, and History.",
                iconName: "safari.fill",
                color: .blue,
                service: SafariService.shared,
                binding: safariEnabled
            ),
            ServiceConfig(
                name: "Shortcuts",
                summary:
                    "List, run, view, and start creating shortcuts on your Mac. A new shortcut is added only after you confirm it in Shortcuts.",
                iconName: "square.2.layers.3d",
                color: .indigo,
                service: ShortcutsService.shared,
                binding: shortcutsEnabled
            ),
            ServiceConfig(
                name: "Terminal",
                summary: "Offer your own command-line tools to AI apps.",
                iconName: "apple.terminal.fill",
                color: .gray.mix(with: .black, by: 0.5),
                service: TerminalService.shared,
                binding: terminalEnabled
            ),
            ServiceConfig(
                name: "Voice Memos",
                summary: "Fetch recordings from Voice Memos, with their transcripts and audio, and rename them.",
                iconName: "waveform",
                color: .red,
                service: VoiceMemosService.shared,
                binding: voiceMemosEnabled
            ),
        ]
        if VoicemailService.isSupported {
            configs.append(
                ServiceConfig(
                    name: "Voicemail",
                    summary: "Fetch the voicemails synced from your iPhone, with their transcripts and audio.",
                    iconName: "recordingtape",
                    color: .green,
                    service: VoicemailService.shared,
                    binding: voicemailEnabled
                )
            )
        }
        #if WEATHERKIT_AVAILABLE
            configs.append(
                ServiceConfig(
                    name: "Weather",
                    summary: "Get current weather and daily, hourly, and minute-by-minute forecasts.",
                    iconName: "cloud.sun.fill",
                    color: .cyan,
                    service: WeatherService.shared,
                    binding: weatherEnabled
                )
            )
        #endif
        return configs
    }

    static func displayName(for service: any Service) -> String {
        switch service {
        case is AlarmsService: return "Alarms"
        case is CalendarService: return "Calendar"
        case is CaptureService: return "Capture"
        case is ContactsService: return "Contacts"
        case is DeviceService: return "Device"
        case is FilesService: return "Files"
        case is HealthService: return "Health"
        case is HomeService: return "Home"
        case is LocationService: return "Location"
        case is MapsService: return "Maps"
        case is MailService: return "Mail"
        case is MessageService: return "Messages"
        case is MusicService: return "Music"
        case is NotesService: return "Notes"
        case is PhoneService: return "Phone"
        case is RemindersService: return "Reminders"
        case is ShortcutsService: return "Shortcuts"
        case is TerminalService: return "Terminal"
        case is UtilitiesService: return "Utilities"
        case is VoiceMemosService: return "Voice Memos"
        case is VoicemailService: return "Voicemail"
        default:
            #if WEATHERKIT_AVAILABLE
                if service is WeatherService { return "Weather" }
            #endif
            return service.serviceID
        }
    }
}

@MainActor
final class ServerController: ObservableObject {
    @Published var serverStatus: String = "Starting..."

    /// Connections waiting for a person's decision, keyed by
    /// ``ClientCredentialStore/Request/approvalKey(connectionID:)``:
    /// connections with the same credential or verified signature share a window,
    /// and each other connection gets its own.
    private var approvals = ApprovalQueue<ClientCredentialStore.Request, ApprovalWaiter>()
    private let approvalWindowController = ConnectionApprovalWindowController()
    /// Apps that wait for the owner to approve public access through OAuth, keyed by request ID.
    private var oauthApprovals = ApprovalQueue<OAuthApprovalRequest, OAuthApprovalWaiter>(
        policy: ApprovalPolicy(denialCooldown: .seconds(OAuthAuthority.denialCooldown))
    )

    private let networkManager = ServerNetworkManager()

    // MARK: - AppStorage for Service Enablement States
    @AppStorage("alarmsEnabled") private var alarmsEnabled = false
    @AppStorage("calendarEnabled") private var calendarEnabled = false
    @AppStorage("captureEnabled") private var captureEnabled = false
    @AppStorage("contactsEnabled") private var contactsEnabled = false
    @AppStorage("deviceEnabled") private var deviceEnabled = false
    @AppStorage("filesEnabled") private var filesEnabled = false
    @AppStorage("healthEnabled") private var healthEnabled = false
    @AppStorage("homeEnabled") private var homeEnabled = false
    @AppStorage("locationEnabled") private var locationEnabled = false
    @AppStorage("mapsEnabled") private var mapsEnabled = true  // Default enabled
    @AppStorage("mailEnabled") private var mailEnabled = false
    @AppStorage("messagesEnabled") private var messagesEnabled = false
    @AppStorage("musicEnabled") private var musicEnabled = false
    @AppStorage("notesEnabled") private var notesEnabled = false
    @AppStorage("phoneEnabled") private var phoneEnabled = false
    @AppStorage("photosEnabled") private var photosEnabled = false
    @AppStorage("remindersEnabled") private var remindersEnabled = false
    @AppStorage("safariEnabled") private var safariEnabled = false
    @AppStorage("shortcutsEnabled") private var shortcutsEnabled = false
    @AppStorage("terminalEnabled") private var terminalEnabled = false
    @AppStorage("utilitiesEnabled") private var utilitiesEnabled = true  // Default enabled
    @AppStorage("voiceMemosEnabled") private var voiceMemosEnabled = false
    @AppStorage("voicemailEnabled") private var voicemailEnabled = false
    @AppStorage("weatherEnabled") private var weatherEnabled = false

    // MARK: - Client Credentials
    private let credentials = ClientCredentialStore(storage: KeychainClientRecordStorage())
    /// The open connections that each credential or trusted signature let in or was issued to,
    /// so that removing a trusted client closes them.
    private var credentialSessions = CredentialSessions()
    /// Which clients already got a connection notification, and which connection belongs to which client.
    private var connectionNotifications = ConnectionNotificationCoalescer()
    private var notifiedClients: [UUID: String] = [:]

    // MARK: - AppStorage for Disabled Tools
    @AppStorage("disabledTools") private var disabledToolsData = Data()
    private var disabledToolsGeneration = 0

    // MARK: - Remote Access
    @AppStorage("remoteAccessEnabled") private var remoteAccessEnabled = false
    @AppStorage("remoteAccessPort") private var remoteAccessPortValue = Int(RemoteAccessServer.defaultPort)
    /// The host name for iMCP's node, or empty for one made from the Mac's name.
    @AppStorage("remoteAccessHostname") private var remoteAccessHostnameValue = ""
    /// Whether the server is also open to the internet through Tailscale Funnel. Off by default.
    @AppStorage("remoteAccessFunnelEnabled") private var remoteAccessFunnelEnabled = false
    @Published private(set) var remoteAccessState: RemoteAccessServer.State = .off
    private let tokenStore = AccessTokenStore.shared
    /// The apps that the owner approved through OAuth, for Settings.
    let oauthConnections = OAuthConnectionsModel()
    /// Manages Cloudflare Tunnel login, API provisioning, and `cloudflared` process lifecycle.
    let cloudflareTunnel = CloudflareTunnelController()
    /// The hub Worker at the shared address: this Mac's heartbeats, shared settings and shared OAuth grants.
    private(set) lazy var hub = HubController(tunnel: cloudflareTunnel)
    private var cloudflareCancellables: Set<AnyCancellable> = []
    /// Applies remote access settings in the order that they change.
    private var remoteAccessConfigurationTask: Task<Void, Never>?

    // MARK: - Computed Properties for Service Configurations and Bindings
    var computedServiceConfigs: [ServiceConfig] {
        ServiceRegistry.configureServices(
            alarmsEnabled: $alarmsEnabled,
            calendarEnabled: $calendarEnabled,
            captureEnabled: $captureEnabled,
            contactsEnabled: $contactsEnabled,
            deviceEnabled: $deviceEnabled,
            filesEnabled: $filesEnabled,
            healthEnabled: $healthEnabled,
            homeEnabled: $homeEnabled,
            locationEnabled: $locationEnabled,
            mapsEnabled: $mapsEnabled,
            mailEnabled: $mailEnabled,
            messagesEnabled: $messagesEnabled,
            musicEnabled: $musicEnabled,
            notesEnabled: $notesEnabled,
            phoneEnabled: $phoneEnabled,
            photosEnabled: $photosEnabled,
            remindersEnabled: $remindersEnabled,
            safariEnabled: $safariEnabled,
            shortcutsEnabled: $shortcutsEnabled,
            terminalEnabled: $terminalEnabled,
            utilitiesEnabled: $utilitiesEnabled,
            voiceMemosEnabled: $voiceMemosEnabled,
            voicemailEnabled: $voicemailEnabled,
            weatherEnabled: $weatherEnabled
        )
    }

    private var currentServiceBindings: [String: Binding<Bool>] {
        var bindings = Dictionary(
            uniqueKeysWithValues: computedServiceConfigs.map {
                ($0.id, $0.binding)
            }
        )
        // Utilities has no toggle in the menu, so it has no config,
        // but its tools still need a binding to be listed and called.
        bindings[String(describing: UtilitiesService.self)] = $utilitiesEnabled
        return bindings
    }

    // MARK: - Trusted Clients Management

    /// The clients that connect without an approval dialog, sorted by name.
    var trustedClients: [ClientRecord] {
        credentials.trustedRecords
    }

    /// The names of clients that an earlier version trusted by name.
    /// They need approval again, because a name doesn't identify a client.
    var legacyTrustedClientNames: [String] {
        credentials.legacyTrustedNames
    }

    /// Revokes the credential or the trusted signature of a client and closes its connections.
    func removeTrustedClient(_ record: ClientRecord) {
        objectWillChange.send()
        let removal = credentials.remove(id: record.id, sessions: &credentialSessions)
        if let error = removal.error {
            log.error("Failed to remove trusted client: \(String(describing: error), privacy: .public)")
        }
        closeConnections(removal.connections)
    }

    func removeLegacyTrustedClient(_ name: String) {
        objectWillChange.send()
        credentials.removeLegacyTrustedName(name)
    }

    /// Revokes every credential and trusted signature, and closes the connections that used one.
    func resetTrustedClients() {
        objectWillChange.send()
        let removal = credentials.removeAll(sessions: &credentialSessions)
        if let error = removal.error {
            log.error("Failed to remove trusted clients: \(String(describing: error), privacy: .public)")
        }
        closeConnections(removal.connections)
    }

    /// Closes connections whose credential or trusted signature was removed.
    private func closeConnections(_ connectionIDs: Set<UUID>) {
        guard !connectionIDs.isEmpty else { return }
        log.notice("Closing \(connectionIDs.count) connection(s) whose trusted client was removed")
        Task {
            for id in connectionIDs {
                await networkManager.removeConnection(id)
            }
        }
    }

    // MARK: - Disabled Tools Management
    var disabledTools: Set<String> {
        get {
            guard !disabledToolsData.isEmpty else { return [] }
            do {
                return try JSONDecoder().decode(Set<String>.self, from: disabledToolsData)
            } catch {
                log.error(
                    "Couldn't decode the disabled tools, so every tool reads as enabled: \(error.localizedDescription, privacy: .private)"
                )
                return []
            }
        }
        set {
            objectWillChange.send()
            do {
                disabledToolsData = try JSONEncoder().encode(newValue)
            } catch {
                log.error(
                    "Couldn't encode the disabled tools, so they won't persist: \(error.localizedDescription, privacy: .private)"
                )
                disabledToolsData = Data()
            }
            disabledToolsGeneration += 1
            let generation = disabledToolsGeneration
            Task { await networkManager.updateDisabledTools(newValue, generation: generation) }
        }
    }

    func isToolEnabled(_ name: String) -> Bool {
        !disabledTools.contains(name)
    }

    func setTool(_ name: String, enabled: Bool) {
        var tools = disabledTools
        if enabled {
            tools.remove(name)
        } else {
            tools.insert(name)
        }
        disabledTools = tools
    }

    /// Tells clients to list the tools again after a service's "Allow tools that make changes" setting
    /// changed which of its tools it offers.
    func toolListChanged() {
        Task { await networkManager.updateServiceBindings(self.currentServiceBindings) }
    }

    /// Turns a service on or off. Home access is only asked for with Allow,
    /// so turning Home on without it opens the Home settings, unless the caller shows Allow itself.
    func setService(_ config: ServiceConfig, enabled: Bool, showsHomeSettings: Bool = true) {
        Task {
            await setServiceAndWait(config, enabled: enabled, showsHomeSettings: showsHomeSettings)
        }
    }

    /// Turns a service on or off and waits for activation and binding updates to finish.
    /// Onboarding uses this to activate multiple services sequentially so macOS permission prompts don't collide.
    func setServiceAndWait(_ config: ServiceConfig, enabled: Bool, showsHomeSettings: Bool = true) async {
        objectWillChange.send()
        config.binding.wrappedValue = enabled

        if enabled, await !config.isActivated {
            do {
                if config.service is HomeService {
                    if try await !HomeService.shared.activateAskingUser() {
                        self.objectWillChange.send()
                        config.binding.wrappedValue = false
                    }
                } else {
                    try await config.service.activate()
                }
            } catch {
                self.objectWillChange.send()
                config.binding.wrappedValue = false
                if showsHomeSettings, (error as? HomeService.SetupError)?.needsHomeAccess == true {
                    UserDefaults.standard.set(
                        SettingsPane.service(config.id).rawValue,
                        forKey: "settingsPane"
                    )
                    SettingsWindowController.shared.show()
                }
            }
            // Settings stays behind other windows after a permission prompt closes,
            // so bring iMCP back to the front.
            NSApp.activate(ignoringOtherApps: true)
        }
        if MobileService.serves(config.service) {
            // The Mac listens for paired devices only while a mobile service is on.
            await MobileService.shared.servicesChanged()
        }
        await networkManager.updateServiceBindings(self.currentServiceBindings)
        if enabled { self.refreshEngineTools() }
        if enabled, config.service is TerminalService, HomeService.shared.state() != .notBundled {
            TerminalService.shared.scanInBackground()
        }
    }

    /// Asks iMCP Helper for the tools of the engines whose services are on,
    /// and tells clients when they changed.
    func refreshEngineTools() {
        for config in computedServiceConfigs where config.binding.wrappedValue {
            let engine: String
            switch config.service {
            case is NotesService: engine = EngineCatalog.notesEngine
            case is MailService: engine = EngineCatalog.mailEngine
            default: continue
            }
            guard EngineCatalog.shared.isBundled(engine) else { continue }
            Task {
                do {
                    guard try await EngineCatalog.shared.refresh(engine) else { return }
                    objectWillChange.send()
                    await networkManager.updateServiceBindings(self.currentServiceBindings)
                } catch {
                    log.error(
                        "Couldn't list the \(engine, privacy: .public) engine's tools: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        }
    }

    /// Adds the app's own tools for what an engine can do without the helper.
    /// Asks the apps that iMCP opened for tool calls to quit as iMCP quits.
    /// This runs on the main thread, which the launcher's workspace calls need,
    /// so it waits by running the run loop, and gives up after a few seconds.
    private static func quitAppsIMCPOpenedBeforeExit() {
        let finished = OSAllocatedUnfairLock(initialState: false)
        Task {
            await AppLauncher.shared.quitAppsIMCPOpened()
            finished.withLock { $0 = true }
        }
        let deadline = Date().addingTimeInterval(3)
        while !finished.withLock({ $0 }), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    private static func addEngineCompanions() {
        let attachment = "notes_add_attachment"
        EngineCatalog.shared.setCompanions(
            [
                EngineCompanions.clipboardAttachment(
                    read: { try await MainActor.run { try ClipboardFile.read(from: .general) } },
                    isAttachmentOff: { RemindersQuery.isToolDisabled(attachment) },
                    attach: { arguments in
                        guard let tool = NotesService.shared.tools.first(where: { $0.name == attachment })
                        else { throw EngineError("\(attachment) isn't available.") }
                        return try await tool.callAsFunction(arguments)
                    }
                )
            ],
            for: EngineCatalog.notesEngine
        )
        // A trash or move of a note with attachments goes through iMCP's own guarded code (see NotesAttachmentTrash).
        EngineCatalog.shared.setInterceptor(
            { tool, arguments in
                guard NotesAttachmentTrash.tools.contains(tool) else { return nil }
                let attachmentGuard = NotesAttachmentGuard.live(reader: NotesService.shared.attachmentReader)
                let trash = NotesAttachmentTrash(
                    mapper: NotesService.shared.idMapper,
                    runner: AppleNotesScriptRunner(),
                    attachmentGuard: attachmentGuard,
                    recovery: LiveNotesRecovery(runner: AppleNotesScriptRunner(), attachmentGuard: attachmentGuard)
                )
                return try await trash.intercept(tool: tool, arguments: arguments)
            },
            for: EngineCatalog.notesEngine
        )
    }

    // MARK: - Remote Access Management
    var isRemoteAccessEnabled: Bool {
        get { remoteAccessEnabled }
        set {
            objectWillChange.send()
            remoteAccessEnabled = newValue
            applyRemoteAccessConfiguration()
        }
    }

    var isRemoteAccessFunnelEnabled: Bool {
        get { remoteAccessFunnelEnabled }
        set {
            guard newValue != remoteAccessFunnelEnabled else { return }
            objectWillChange.send()
            remoteAccessFunnelEnabled = newValue
            applyRemoteAccessConfiguration()
        }
    }

    var remoteAccessPort: Int {
        get { remoteAccessPortValue }
        set {
            let port = min(max(newValue, 1), Int(UInt16.max))
            guard port != remoteAccessPortValue else { return }
            objectWillChange.send()
            remoteAccessPortValue = port
            applyRemoteAccessConfiguration()
        }
    }

    /// The host name that iMCP's node asks for on the tailnet.
    /// Setting an empty name goes back to one made from the Mac's name.
    var remoteAccessHostname: String {
        get { remoteAccessHostnameValue.isEmpty ? defaultRemoteAccessHostname : remoteAccessHostnameValue }
        set {
            let name = RemoteAccessServer.sanitizedHostname(newValue) ?? ""
            let value = name == defaultRemoteAccessHostname ? "" : name
            guard value != remoteAccessHostnameValue else { return }
            objectWillChange.send()
            remoteAccessHostnameValue = value
            applyRemoteAccessConfiguration()
        }
    }

    /// A host name made from the Mac's name when iMCP starts.
    private(set) lazy var defaultRemoteAccessHostname = RemoteAccessServer.defaultHostname(
        computerName: Host.current().localizedName
    )

    /// Starts iMCP's node again with an auth key, which logs it in without a browser.
    func logInToRemoteAccess(authKey: String) {
        let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        afterRemoteAccessConfiguration { await $0.logIn(authKey: key) }
    }

    /// Starts iMCP's node again, such as to get a new login URL.
    func restartRemoteAccessNode() {
        afterRemoteAccessConfiguration { await $0.restartNode() }
    }

    /// Logs iMCP's node out of the tailnet.
    func logOutOfRemoteAccess() {
        afterRemoteAccessConfiguration { await $0.logOut() }
    }

    var accessTokens: [AccessToken] {
        tokenStore.all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every tool that iMCP has, whether or not its service is on.
    var allTools: [Tool] {
        ServiceRegistry.services.flatMap(\.tools)
    }

    /// Each service's tools, in Settings order, with Utilities last.
    var toolGroups: [ToolGroup] {
        var groups = computedServiceConfigs.map { ToolGroup(name: $0.name, tools: $0.service.tools) }
        groups.append(ToolGroup(name: "Utilities", tools: UtilitiesService.shared.tools))
        return groups
    }

    /// The tools that iMCP's own settings let clients use:
    /// their services are on and the tools aren't turned off.
    var availableToolNames: Set<String> {
        let disabled = disabledTools
        let bindings = currentServiceBindings
        var names: Set<String> = []
        for service in ServiceRegistry.services
        where bindings[String(describing: type(of: service))]?.wrappedValue == true {
            for tool in service.tools where !disabled.contains(tool.name) {
                names.insert(tool.name)
            }
        }
        return names
    }

    /// Why iMCP can't read its access tokens, or `nil` if it can.
    var accessTokenStorageError: String? {
        tokenStore.storageError?.localizedDescription
    }

    /// Creates an access token and returns its secret, which iMCP can't show again.
    /// Throws if iMCP can't save the token.
    func createAccessToken(name: String, permissions: ToolPermissions) throws -> String {
        let (token, secret) = AccessToken.make(name: name, permissions: permissions)
        objectWillChange.send()
        try tokenStore.add(token)
        return secret
    }

    /// Changes a token's name and permissions.
    /// If iMCP can't save the change, the token stops working until a change saves.
    func updateAccessToken(id: UUID, name: String, permissions: ToolPermissions) throws {
        objectWillChange.send()
        do {
            try tokenStore.modify(id: id) {
                $0.name = name
                $0.permissions = permissions
            }
        } catch {
            Task { await networkManager.remoteAccess.closeSessions(forToken: id) }
            throw error
        }
        Task { await networkManager.remoteAccess.notifyToolListChanged(forToken: id) }
    }

    /// Gives a token a new secret and returns it.
    /// Clients that use the old secret lose access,
    /// even if iMCP can't save the new secret.
    func rerollAccessToken(id: UUID) throws -> String? {
        objectWillChange.send()
        defer { Task { await networkManager.remoteAccess.closeSessions(forToken: id) } }
        return try tokenStore.modify(id: id) { $0.reroll() }
    }

    /// Deletes a token.
    /// Clients that use it lose access, even if iMCP can't save the deletion.
    func deleteAccessToken(id: UUID) throws {
        objectWillChange.send()
        defer { Task { await networkManager.remoteAccess.closeSessions(forToken: id) } }
        try tokenStore.remove(id: id)
    }

    /// All currently active public MCP endpoints (`https://<host>/mcp`) from Cloudflare Tunnel and Tailscale Funnel.
    var activePublicURLs: [(provider: String, url: String)] {
        var urls: [(provider: String, url: String)] = []
        if let cfURL = cloudflareTunnel.state.activeURL {
            urls.append(("Cloudflare Tunnel", cfURL))
        }
        if case .running(let endpoint) = remoteAccessState,
            case .active(let funnelURL) = endpoint.funnel
        {
            urls.append(("Tailscale Funnel", funnelURL))
        }
        return urls
    }

    /// Preferred URL shown in token setup instructions.
    var preferredClientEndpoint: String? {
        activePublicURLs.first?.url ?? remoteAccessState.endpoint
    }

    func refreshRemoteMobileConfiguration() {
        applyRemoteAccessConfiguration()
        if remoteAccessEnabled {
            afterRemoteAccessConfiguration { await $0.refreshStatusNow() }
        }
    }

    /// Debug captures of Settings draw the views only, so nothing connects to the network.
    static var isCapturingSettings: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains {
                $0.hasPrefix("--snapshot-settings=") || $0.hasPrefix("--snapshot-onboarding")
            }
        #else
            false
        #endif
    }

    private func applyRemoteAccessConfiguration() {
        guard !Self.isCapturingSettings else { return }
        let mobileVPNEnabled =
            UserDefaults.standard.object(forKey: MobileService.tailscaleVPNEnabledKey) as? Bool ?? true
        let storedMobilePort = UserDefaults.standard.integer(forKey: MobileService.remotePortKey)
        let mobilePort: UInt16? =
            mobileVPNEnabled
            ? ((storedMobilePort > 0 && storedMobilePort <= Int(UInt16.max))
                ? UInt16(storedMobilePort) : MobileLink.defaultRemotePort)
            : nil
        let configuration = RemoteAccessServer.Configuration(
            isEnabled: remoteAccessEnabled,
            port: UInt16(clamping: remoteAccessPortValue),
            hostname: remoteAccessHostname,
            funnelEnabled: remoteAccessFunnelEnabled,
            cloudflareHostname: cloudflareTunnel.activeHostname,
            cloudflareAliasHostnames: cloudflareTunnel.activeAliasHostnames,
            mobilePort: mobilePort
        )
        afterRemoteAccessConfiguration { await $0.configure(configuration) }
    }

    /// Runs remote access changes one at a time, in the order that they're made.
    private func afterRemoteAccessConfiguration(_ body: @escaping @Sendable (RemoteAccessServer) async -> Void) {
        let previous = remoteAccessConfigurationTask
        let networkManager = self.networkManager
        remoteAccessConfigurationTask = Task {
            await previous?.value
            await body(await networkManager.remoteAccess)
        }
    }

    // MARK: - OAuth Approval

    /// Asks the owner to approve an app that wants public access, and waits for the answer.
    /// A denial, an expiry, and a refusal for too many requests all answer `.denied`.
    func requestOAuthApproval(_ request: OAuthApprovalRequest) async -> OAuthDecision {
        await withCheckedContinuation { continuation in
            let admission = oauthApprovals.enqueue(
                key: request.id,
                cooldownKey: OAuthAuthority.throttleKey(clientID: request.clientID, remote: request.remote),
                request: request,
                id: request.id,
                waiter: OAuthApprovalWaiter(resume: { continuation.resume(returning: $0) }),
                now: .now
            )
            switch admission {
            case .show(let deadline):
                scheduleOAuthExpiry(at: deadline)
                if let entry = oauthApprovals.entries.last { presentOAuthApproval(entry) }
            case .queued(let deadline):
                scheduleOAuthExpiry(at: deadline)
            case .coalesced, .rejected:
                continuation.resume(returning: .denied)
            }
        }
    }

    private func presentOAuthApproval(_ entry: ApprovalQueue<OAuthApprovalRequest, OAuthApprovalWaiter>.Entry) {
        let key = entry.key
        // The authority holds the code and compares it by request ID; the window and the phone never get it.
        let request = entry.request.withoutCode
        let authority = OAuthAuthority.shared
        approvalWindowController.showOAuthApprovalWindow(
            id: key,
            request: request,
            enabledServiceNames: computedServiceConfigs.filter { $0.binding.wrappedValue }.map { $0.name },
            checkCode: { authority.checkVerificationCode($0, forPending: request.id) },
            onApprove: { readOnly, code in
                self.finishOAuthApproval(key: key, decision: .approved(readOnly: readOnly, code: code))
            },
            onDeny: { self.finishOAuthApproval(key: key, decision: .denied) }
        )
        offerOAuthOnPhone(key: key, request: request, authority: authority)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Offers an OAuth approval to the phone. The phone must send back the code that the owner typed;
    /// a wrong one leaves the request open there with a note, until the tries run out.
    private func offerOAuthOnPhone(
        key: String,
        request: OAuthApprovalRequest,
        authority: OAuthAuthority,
        expiresAt: Date? = nil,
        note: String? = nil
    ) {
        var details = [
            "App (the name it gave itself): \(request.clientName)",
            "Returns to: \(request.redirectURI)",
            "Client ID: \(request.clientID)",
            request.confirmationPrompt,
        ]
        if let note { details.insert(note, at: 0) }
        details.append(contentsOf: request.warnings)
        // The setting is read when the prompt goes out and again when the answer arrives.
        let offersFull = request.offersFullAccessOnPhone(allowsFullAccess: RemoteApprovals.allowsFullAccess)
        if request.requestsReadOnlyOnly {
            details.append("The app asked for read-only access, so that is all that it can get.")
        } else if offersFull {
            details.append("Approve read-only, or approve full access to allow tools that change things.")
        } else {
            details.append("Approving on iPhone gives read-only access. Approve on the Mac to allow changes.")
        }
        let deadline =
            expiresAt ?? Date().addingTimeInterval(Double(oauthApprovals.policy.expiry.components.seconds))
        offerOnPhone(
            key: key,
            kind: .oauth,
            title: "Allow “\(request.clientName)” to use iMCP+ over the internet?",
            details: details,
            expiresAt: deadline,
            offersFullAccess: offersFull,
            // A wrong code leaves the request open, so the Mac's window stays until the request ends.
            closesWindow: false
        ) { [weak self] outcome, code in
            self?.answerOAuthFromPhone(
                key: key,
                request: request,
                authority: authority,
                expiresAt: deadline,
                outcome: outcome,
                code: code
            )
        }
    }

    /// Applies the phone's answer to an OAuth request. An approval needs the right code: a missing or wrong one
    /// asks again on the phone, and the last wrong one denies the request.
    private func answerOAuthFromPhone(
        key: String,
        request: OAuthApprovalRequest,
        authority: OAuthAuthority,
        expiresAt: Date,
        outcome: RemoteApprovalOutcome,
        code: String?
    ) {
        var decision = request.phoneDecision(
            for: outcome,
            code: code,
            allowsFullAccess: RemoteApprovals.allowsFullAccess
        )
        if outcome.isApproved {
            guard let code, !code.isEmpty else {
                // An older iPhone sends no code, so it can't approve a sign-in. Ask again there instead.
                offerOAuthOnPhone(
                    key: key,
                    request: request,
                    authority: authority,
                    expiresAt: expiresAt,
                    note: "Update iMCP+ on this iPhone to approve sign-ins here, or approve on the Mac."
                )
                return
            }
            switch authority.checkVerificationCode(code, forPending: request.id) {
            case .accepted:
                break
            case .rejected(let left):
                offerOAuthOnPhone(
                    key: key,
                    request: request,
                    authority: authority,
                    expiresAt: expiresAt,
                    note: "That code didn’t match. \(left) \(left == 1 ? "try" : "tries") left."
                )
                return
            case .exhausted:
                decision = .denied
            }
        }
        finishOAuthApproval(key: key, decision: decision)
        approvalWindowController.closeWindow(for: key)
    }

    /// Closes the prompt for a request that a newer one from the same app replaced. It isn't a denial.
    private func cancelOAuthApproval(id: String) {
        let (waiter, resolution) = oauthApprovals.cancel(id: id)
        waiter?.resume(.denied)
        for entry in resolution.removed {
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
        }
        resolution.promoted.forEach(presentOAuthApproval)
    }

    private func finishOAuthApproval(key: String, decision: OAuthDecision) {
        withdrawFromPhone(key: key)
        let resolution = oauthApprovals.resolve(key: key, approved: decision != .denied, now: .now)
        guard let entry = resolution.removed.first else { return }
        log.notice(
            "\(decision == .denied ? "Denying" : "Approving") public access for app: \(entry.request.clientName, privacy: .public)"
        )
        for (_, waiter) in entry.waiters { waiter.resume(decision) }
        resolution.promoted.forEach(presentOAuthApproval)
    }

    private func scheduleOAuthExpiry(at deadline: ContinuousClock.Instant) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard let self else { return }
            let resolution = self.oauthApprovals.expire(now: .now)
            for entry in resolution.removed {
                self.withdrawFromPhone(key: entry.key)
                self.approvalWindowController.closeWindow(for: entry.key)
                for (_, waiter) in entry.waiters { waiter.resume(.denied) }
            }
            resolution.promoted.forEach(self.presentOAuthApproval)
        }
    }

    // MARK: - Connection Approval Methods

    /// Shows the dialog for a request in the approval queue.
    private func presentApproval(_ entry: ApprovalQueue<ClientCredentialStore.Request, ApprovalWaiter>.Entry) {
        let key = entry.key
        approvalWindowController.showApprovalWindow(
            id: key,
            request: entry.request,
            enabledServiceNames:
                computedServiceConfigs
                .filter { $0.binding.wrappedValue }
                .map { $0.name },
            onApprove: { alwaysTrust in
                self.finishApproval(key: key, approved: true, alwaysTrust: alwaysTrust)
            },
            onDeny: {
                self.finishApproval(key: key, approved: false, alwaysTrust: false)
            }
        )
        offerOnPhone(
            key: key,
            kind: .connection,
            title: entry.request.title,
            details: connectionDetails(entry.request),
            lifetime: approvals.policy.expiry
        ) { [weak self] outcome in
            // Approving from the phone allows this connection once; it never trusts the client.
            self?.finishApproval(key: key, approved: outcome.isApproved, alwaysTrust: false)
        }

        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Approve on iPhone

    /// Approvals that are also on the paired phone, by approval key.
    /// The phone sees a random ID, never the key, which can derive from a credential.
    private var phoneApprovals = PhoneApprovalBindings()

    private func offerOnPhone(
        key: String,
        kind: RemoteApprovalKind,
        title: String,
        details: [String],
        lifetime: Duration,
        offersFullAccess: Bool? = nil,
        onResolved: @escaping @MainActor (RemoteApprovalOutcome) -> Void
    ) {
        offerOnPhone(
            key: key,
            kind: kind,
            title: title,
            details: details,
            expiresAt: Date().addingTimeInterval(Double(lifetime.components.seconds)),
            offersFullAccess: offersFullAccess
        ) { outcome, _ in onResolved(outcome) }
    }

    /// Offers an approval to the phone. `onAnswer` also gets the code that an approval carries.
    /// `closesWindow` closes the Mac's window when the phone answers; an answer that may only ask again
    /// (an OAuth approval with a wrong code) leaves it to `onAnswer`.
    private func offerOnPhone(
        key: String,
        kind: RemoteApprovalKind,
        title: String,
        details: [String],
        expiresAt: Date,
        offersFullAccess: Bool? = nil,
        closesWindow: Bool = true,
        onAnswer: @escaping @MainActor (RemoteApprovalOutcome, String?) -> Void
    ) {
        let id = phoneApprovals.register(key)
        RemoteApprovals.shared.offer(
            RemoteApprovalRequest(
                id: id,
                kind: kind,
                title: title,
                details: details,
                expiresAt: expiresAt,
                offersFullAccess: offersFullAccess
            )
        ) { [weak self] (outcome: RemoteApprovalOutcome, code: String?) in
            // Runs on the main actor, after the hop from the broker:
            // the answer counts only for this request, not a later one with the same key.
            guard let self else { return }
            self.phoneApprovals.answer(
                key: key,
                id: id,
                outcome: outcome,
                resolve: { onAnswer($0, code) },
                closeWindow: { if closesWindow { self.approvalWindowController.closeWindow(for: key) } }
            )
        }
    }

    /// Removes an approval from the phone once the Mac has decided it.
    private func withdrawFromPhone(key: String) {
        guard let id = phoneApprovals.remove(key) else { return }
        RemoteApprovals.shared.withdraw(id)
    }

    private func connectionDetails(_ request: ClientCredentialStore.Request) -> [String] {
        [
            "Client: \(request.displayName)",
            request.verifiedPublisherAccessibilityLabel,
            request.identityNote,
            request.sharedAccessNote,
        ].compactMap { $0 }
    }

    /// Applies a person's decision to every connection waiting on the dialog for `key`.
    private func finishApproval(key: String, approved: Bool, alwaysTrust: Bool) {
        withdrawFromPhone(key: key)
        let resolution = approvals.resolve(key: key, approved: approved, now: .now)
        // The request expired or its connections closed while the dialog was open.
        guard let entry = resolution.removed.first else { return }
        let request = entry.request

        if approved && alwaysTrust {
            objectWillChange.send()
            do {
                let trust = try credentials.alwaysTrust(request)
                // Removing the trusted client closes the connections that it was trusted for.
                for case let (connectionID as UUID, _) in entry.waiters {
                    credentialSessions.add(connectionID, credentialID: trust.record.id)
                }
            } catch {
                log.error("Failed to trust client: \(String(describing: error), privacy: .public)")
                showTrustError(error, clientName: request.displayName)
            }

            // Ask for notification permission to alert on future trusted connections.
            UNUserNotificationCenter.current().requestAuthorization(options: [
                .alert, .sound, .badge,
            ]) { granted, error in
                if let error = error {
                    log.error(
                        "Failed to request notification permissions: \(error.localizedDescription)"
                    )
                } else {
                    log.info("Notification permissions granted: \(granted)")
                }
            }
        }

        log.notice(
            "\(approved ? "Approving" : "Denying") \(entry.waiters.count) connection(s) for client: \(request.displayName)"
        )
        for (_, waiter) in entry.waiters {
            approved ? waiter.approve(request.admission) : waiter.deny()
        }
        resolution.promoted.forEach(presentApproval)
    }

    /// Denies requests that waited too long, and closes their dialogs.
    private func expireApprovals() {
        let resolution = approvals.expire(now: .now)
        for entry in resolution.removed {
            log.notice("Approval request for client \(entry.request.displayName) expired")
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
            for (_, waiter) in entry.waiters {
                waiter.deny()
            }
        }
        resolution.promoted.forEach(presentApproval)
    }

    /// Releases what the app holds for a connection that closed.
    private func connectionClosed(_ connectionID: UUID) {
        if let client = notifiedClients.removeValue(forKey: connectionID) {
            connectionNotifications.disconnected(client: client, now: Date())
        }
        credentialSessions.remove(connectionID)
        cancelApproval(for: connectionID)
        PhotosService.removeReferenceFiles(for: connectionID)
    }

    /// Stops waiting for a decision on a connection that closed.
    func cancelApproval(for connectionID: UUID) {
        let (waiter, resolution) = approvals.cancel(id: connectionID)
        waiter?.deny()
        for entry in resolution.removed {
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
        }
        resolution.promoted.forEach(presentApproval)
    }

    private func scheduleExpiry(at deadline: ContinuousClock.Instant) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.expireApprovals()
        }
    }

    init() {
        ServiceWrites.migrateLegacySettings()
        // Before anything reads the per-tool switches: a Reminders tool that takes over from an engine tool
        // that was off starts off too. Nothing is ever turned on. Settings says what moved.
        RemindersMigration.migrate()
        // Then the switches of engine tools that took new names follow them (after the step above, whose steps name
        // the tools as they were called then).
        ToolNameMigration.migrateDisabledTools()
        cloudflareTunnel.canRun = !Self.isCapturingSettings
        cloudflareTunnel.onActiveHostnameChanged = { [weak self] _ in
            self?.applyRemoteAccessConfiguration()
        }
        cloudflareTunnel.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cloudflareCancellables)
        hub.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cloudflareCancellables)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.cloudflareTunnel.stopRunningProcess()
                Self.quitAppsIMCPOpenedBeforeExit()
            }
            .store(in: &cloudflareCancellables)

        EngineCatalog.shared.connect { try await HomeService.shared.engine($0) }
        // A restarted helper may carry other engines (after an install, for example), so list their tools again.
        let onHelperRestart: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.refreshEngineTools() }
        }
        Task { await HomeService.shared.setHelperRestartHandler(onHelperRestart) }
        Self.addEngineCompanions()

        let isHomeOn = UserDefaults.standard.bool(forKey: "homeEnabled")
        Task { await HomeService.shared.carryOverHomeAccess(isHomeOn: isHomeOn) }

        // No client can still read the image files that an earlier launch wrote.
        PhotosService.removeAllReferenceFiles()

        // A tool that a client adds shows in Settings and in clients' lists at once.
        TerminalService.shared.onToolsChanged = { [weak self] in
            Task { @MainActor in
                self?.objectWillChange.send()
                self?.toolListChanged()
            }
        }
        // Look for command-line tools in the background, so that Settings and clients have the result ready.
        if UserDefaults.standard.bool(forKey: "terminalEnabled"), HomeService.shared.state() != .notBundled {
            TerminalService.shared.scanInBackground()
        }

        // A capture of Settings draws the views only, so it never listens for clients.
        guard !Self.isCapturingSettings else { return }

        Task { [self] in
            // Initialize bindings from AppStorage before the server starts.
            // The menu sends the enabled state only when its content first appears,
            // so read the stored value here, before the socket accepts connections.
            await networkManager.setEnabled(UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? true)
            await networkManager.updateServiceBindings(self.currentServiceBindings)
            await networkManager.updateDisabledTools(self.disabledTools, generation: 0)
            self.refreshEngineTools()

            // Register the approval handler before listening on the socket.
            // Otherwise the first connection after launch is rejected
            // immediately because the handler is still nil.
            await networkManager.setConnectionClosedHandler { [weak self] connectionID in
                await self?.connectionClosed(connectionID)
            }
            await networkManager.setConnectionApprovalHandler {
                [weak self] connectionID, clientInfo, credential, pairing, verification, clientApplicationURL in
                guard let self = self else {
                    return nil
                }

                log.debug("ServerManager: Approval handler called for client \(clientInfo.name)")

                // Bridge approval UI actions back into the async handler.
                return await withCheckedContinuation { continuation in
                    let resumeGate = ResumeGate()
                    let resumeOnce: (ClientAdmission?) async -> Void = { value in
                        guard await resumeGate.shouldResume() else { return }
                        continuation.resume(returning: value)
                    }

                    Task { @MainActor in
                        self.showConnectionApprovalAlert(
                            connectionID: connectionID,
                            clientName: clientInfo.name,
                            credential: credential,
                            pairing: pairing,
                            verification: verification,
                            clientApplicationURL: clientApplicationURL,
                            approve: { admission in
                                Task { await resumeOnce(admission) }
                            },
                            deny: {
                                Task { await resumeOnce(nil) }
                            }
                        )
                    }
                }
            }

            await self.networkManager.start()
            self.updateServerStatus("Running")

            // A paired iPhone or iPad that asks for the Mac's tools gets iMCP's usual handlers,
            // whether it pairs now or while iMCP is already serving.
            let networkManager = self.networkManager
            await MobileService.shared.setMacToolServerProvider { device in
                await networkManager.siriToolServer(device: device)
            }
            // Listen for a paired iPhone or iPad so it can sync before the first tool call
            // or receive approval requests even when Health and Alarms are off.
            if !Self.isCapturingSettings,
                self.alarmsEnabled || self.deviceEnabled || self.healthEnabled
                    || MobileService.shared.hasPairedDevice
            {
                try? await MobileService.shared.start()
            }
            await self.networkManager.remoteAccess.setHandlers(
                state: { [weak self] state in
                    Task { @MainActor in self?.remoteAccessState = state }
                    Task {
                        if case .running(let endpoint) = state {
                            await MobileService.shared.updateRemoteEndpoints(
                                tailnetHost: endpoint.dnsName ?? endpoint.ipv4Address,
                                funnelURL: endpoint.mobileWebSocketURL
                            )
                        } else {
                            await MobileService.shared.updateRemoteEndpoints(tailnetHost: nil, funnelURL: nil)
                        }
                    }
                },
                tokenUsage: { [weak self] in
                    Task { @MainActor in
                        self?.objectWillChange.send()
                        self?.oauthConnections.reload()
                    }
                }
            )
            await self.networkManager.remoteAccess.setSessionStartedHandler { [weak self] info in
                Task { @MainActor in self?.announceConnection(info) }
            }
            await self.networkManager.remoteAccess.setPublicLoopbackHandler { [weak self] loopbackState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch loopbackState {
                    case .listening(let port):
                        self.cloudflareTunnel.handleLoopbackPortChange(port)
                    case .stopped:
                        self.cloudflareTunnel.handleLoopbackPortChange(nil)
                    case .failed(let message):
                        self.cloudflareTunnel.reportLoopbackFailure(message)
                    }
                }
            }
            await self.networkManager.remoteAccess.setMobileHandlers(
                tcp: { connection in await MobileService.shared.acceptTailnetConnection(connection) },
                webSocket: { wire, transportMode in
                    await MobileService.shared.acceptWebSocket(wire, transportMode: transportMode)
                }
            )
            await self.networkManager.remoteAccess.setOAuthApprovalHandler { [weak self] request in
                guard let self else { return .denied }
                return await self.requestOAuthApproval(request)
            }
            await self.networkManager.remoteAccess.setOAuthCancelHandler { [weak self] id in
                Task { @MainActor in self?.cancelOAuthApproval(id: id) }
            }
            self.oauthConnections.didRevoke = { [weak self] id in
                guard let self else { return }
                Task { await self.networkManager.remoteAccess.closeSessions(forToken: id) }
            }
            self.oauthConnections.didChangeAccess = { [weak self] id in
                guard let self else { return }
                Task { await self.networkManager.remoteAccess.notifyToolListChanged(forToken: id) }
            }
            self.applyRemoteAccessConfiguration()
            self.hub.onSettingsApplied = { [weak self] keys in self?.applySyncedSettings(keys) }
            self.hub.mobileDomainsProvider = { await MobileService.shared.liveDomains() }
            self.hub.start()
        }
    }

    /// Picks up settings that another Mac changed, which the hub just wrote to `UserDefaults`.
    ///
    /// A service turned on elsewhere is only switched on here, never activated: activating can ask for access
    /// with a modal alert, which on a Mac nobody is watching blocks the main thread (and with it the hub and the
    /// tunnel). A service without access here answers its calls with the usual error until someone allows it.
    private func applySyncedSettings(_ keys: Set<String>) {
        objectWillChange.send()
        let servicesChanged = !keys.isDisjoint(with: SyncedSettings.serviceKeys)
        // The iPhone's activity history is part of its configuration, as when the toggle changes here.
        let activityChanged = keys.contains(MobileService.activityHistoryKey)
        // A phone-domain preference changed on another Mac goes to the phone in its configuration.
        let phonePreferencesChanged = !keys.isDisjoint(
            with: Set(MobileDomain.allCases.map(\.preferenceKey))
                .union(MobileDomain.allCases.map(\.preferenceTimeKey))
        )
        if activityChanged { refreshRemoteMobileConfiguration() }
        disabledToolsGeneration += 1
        let generation = disabledToolsGeneration
        let tools = disabledTools
        Task {
            if servicesChanged { await MobileService.shared.servicesChanged() }
            if activityChanged { await MobileService.shared.applyTransportSettings() }
            if phonePreferencesChanged { await MobileService.shared.pushConfiguration() }
            await networkManager.updateDisabledTools(tools, generation: generation)
            await networkManager.updateServiceBindings(self.currentServiceBindings)
            self.refreshEngineTools()
        }
    }

    /// Sends every service's binding to the server, including Utilities, which has no toggle.
    /// Called by the UI when service toggles change.
    func updateServiceBindings() async {
        await networkManager.updateServiceBindings(currentServiceBindings)
    }

    func startServer() async {
        await networkManager.start()
        updateServerStatus("Running")
        // Stopping the server turns off remote access until the settings are applied again.
        applyRemoteAccessConfiguration()
    }

    func stopServer() async {
        cloudflareTunnel.stopRunningProcess()
        await networkManager.stop()
        updateServerStatus("Stopped")
    }

    func setEnabled(_ enabled: Bool) async {
        guard !Self.isCapturingSettings else { return }
        await networkManager.setEnabled(enabled)
        updateServerStatus(enabled ? "Running" : "Disabled")
    }

    private func updateServerStatus(_ status: String) {
        log.info("Server status updated: \(status)")
        self.serverStatus = status
    }

    /// Posts the notification for a connection, unless the setting or the coalescer says to stay quiet.
    private func announceConnection(_ info: ConnectionNotificationInfo, connectionID: UUID? = nil) {
        // A remote session has no close event here, so its quiet time starts when it connects.
        let key = info.clientName
        let shouldNotify = connectionNotifications.connected(
            client: key,
            mode: ConnectionNotificationMode.current(),
            now: Date()
        )
        if let connectionID {
            notifiedClients[connectionID] = key
        } else {
            connectionNotifications.disconnected(client: key, now: Date())
        }
        guard shouldNotify, !MutedConnectionApps.load().isMuted(key) else { return }

        let message = ConnectionNotificationContent(info)
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        content.threadIdentifier = message.threadIdentifier
        content.categoryIdentifier = ConnectionNotificationContent.categoryIdentifier
        content.userInfo = message.userInfo

        let request = UNNotificationRequest(
            identifier: "\(message.threadIdentifier)-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                log.error("Failed to send notification: \(error.localizedDescription)")
            } else {
                log.info("Sent notification for client connection: \(info.clientName)")
            }
        }
    }

    private func showConnectionApprovalAlert(
        connectionID: UUID,
        clientName: String,
        credential: String?,
        pairing: PairingOffer?,
        verification: ClientVerification,
        clientApplicationURL: URL?,
        approve: @escaping (ClientAdmission) -> Void,
        deny: @escaping () -> Void
    ) {
        log.notice("Connection approval requested for client: \(clientName)")

        // Only a trusted credential or signature skips the dialog; the reported name never does.
        let request: ClientCredentialStore.Request
        switch credentials.evaluate(
            credential: credential,
            pairing: pairing,
            verification: verification,
            claimedName: clientName
        ) {
        case .approve(let record):
            log.notice(
                "Client \(record.displayName) presented a trusted \(record.signature == nil ? "credential" : "signature"), auto-approving"
            )
            credentialSessions.add(connectionID, credentialID: record.id)
            approve(record.admission)

            // Notify the user on auto-approved connections.
            let signature = verification.verifiedClient?.signature ?? record.signature
            announceConnection(
                ConnectionNotificationInfo(
                    clientName: record.displayName,
                    publisher: signature?.publisher,
                    isSigned: signature != nil,
                    route: .thisMac,
                    trust: record.signature == nil ? .credential : .signature
                ),
                connectionID: connectionID
            )

            return
        case .ask(var pendingRequest):
            pendingRequest.clientApplicationURL = clientApplicationURL
            request = pendingRequest
            // Revoking the credential also closes a connection that waits for approval.
            if let record = pendingRequest.record {
                credentialSessions.add(connectionID, credentialID: record.id)
            }
        }

        if request.hasUnrecognizedCredential {
            log.notice("Client \(clientName) presented a credential that iMCP didn't issue or revoked")
        }
        if let failure = request.pairingFailure {
            // Fail closed: the dialog can allow the client once, but not always.
            log.notice("Client \(clientName) can't pair: \(failure.description, privacy: .public)")
        }

        // Coalesce concurrent approvals for the same credential or signature,
        // and bound the dialogs that clients can open.
        let admission = approvals.enqueue(
            key: request.approvalKey(connectionID: connectionID),
            cooldownKey: request.cooldownKey,
            request: request,
            id: connectionID,
            waiter: ApprovalWaiter(approve: approve, deny: deny),
            now: .now
        )
        switch admission {
        case .show(let deadline):
            scheduleExpiry(at: deadline)
            if let entry = approvals.entries.last {
                presentApproval(entry)
            }
        case .queued(let deadline):
            log.info("Queued approval for client \(clientName) until another dialog closes")
            scheduleExpiry(at: deadline)
        case .coalesced:
            log.info("Added connection to the open approval for client: \(clientName)")
        case .rejected(.coolingDown):
            log.notice("Denied client \(clientName): a request from it was denied moments ago")
            deny()
        case .rejected(.tooManyWaiting):
            log.notice("Denied client \(clientName): too many connections are waiting for approval")
            deny()
        }
    }

    private func showTrustError(_ error: any Swift.Error, clientName: String) {
        let alert = NSAlert()
        alert.messageText = "iMCP+ Couldn't Trust \(clientName)"
        alert.informativeText = """
            The connection is allowed this time, \
            but iMCP couldn't save its trust in the client's signature or credential: \(error)
            """
        alert.alertStyle = .warning
        Task { @MainActor in
            alert.runModal()
        }
    }
}

/// Resumes an app that waits for the owner to decide on public access.
private struct OAuthApprovalWaiter {
    let resume: (OAuthDecision) -> Void
}

/// The callbacks that resume a connection waiting for approval.
private struct ApprovalWaiter {
    let approve: (ClientAdmission) -> Void
    let deny: () -> Void
}

// MARK: - Connection Management Components

extension RemoteAccessServer {
    /// Where iMCP's node keeps its keys and state, in the app's container.
    static var nodeStateDirectory: URL {
        URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "iMCP", directoryHint: .isDirectory)
            .appending(path: "Tailscale", directoryHint: .isDirectory)
    }

    init(tokenStore: AccessTokenStore, networkManager: ServerNetworkManager) {
        self.init(
            tokenStore: tokenStore,
            stateDirectory: Self.nodeStateDirectory,
            makeNode: { try await EmbeddedTailnetNode.start($0) }
        ) { [weak networkManager] tokenID in
            guard let networkManager else { return nil }
            let server = MCP.Server.iMCP()
            // A valid access token approves a remote session,
            // so the session doesn't ask the user.
            let gate = ConnectionApprovalGate()
            try? await gate.approve { true }
            // Read current permissions so changes apply to open sessions.
            let initialClientName =
                tokenStore.token(id: tokenID)?.name
                ?? OAuthAuthority.shared.grant(id: tokenID)?.clientName
                ?? "Remote access"
            await networkManager.registerHandlers(
                for: server,
                connectionID: UUID(),
                client: ToolCallClient(name: initialClientName, isVerified: false),
                gate: gate,
                clientNameProvider: {
                    tokenStore.token(id: tokenID)?.name
                        ?? OAuthAuthority.shared.grant(id: tokenID)?.clientName
                        ?? initialClientName
                },
                isRemote: true,
                isToolAllowed: { tool in
                    // A session belongs to an access token or to an OAuth grant.
                    // Read current permissions so that revoking or editing applies at once.
                    (tokenStore.token(id: tokenID)?.permissions ?? OAuthAuthority.shared.grant(id: tokenID)?.permissions)?
                        .allows(tool) ?? false
                }
            )
            return server
        }
    }
}

extension MCP.Server {
    /// A server for one client connection.
    static func iMCP() -> MCP.Server {
        // Some clients, such as ChatGPT,
        // describe the server to the model with only the first line of the instructions,
        // so keep them on one line.
        MCP.Server(
            name: Bundle.main.name ?? "iMCP",
            version: Bundle.main.shortVersionString ?? "unknown",
            instructions: """
                Use iMCP for apps and data on the user's Mac: \
                Calendar, Contacts, Location, Mail, Maps, Messages, Music, Notes, Phone, Photos, Reminders, Shortcuts, Voice Memos, Voicemail, Weather, \
                and the camera, microphone, and screen. \
                Only the services that the user turns on in iMCP have tools.
                """,
            capabilities: MCP.Server.Capabilities(
                completions: .init(),
                prompts: .init(listChanged: true),
                resources: .init(listChanged: true),
                tools: .init(listChanged: true)
            )
        )
    }
}

// Manages a single MCP connection.
actor MCPConnectionManager {
    private let connectionID: UUID
    private let server: MCP.Server
    private let transport: SocketTransport
    private let parentManager: ServerNetworkManager
    private let approvalGate = ConnectionApprovalGate()
    private var isStopping = false

    /// Creates a manager for a socket whose client passed the code-signing check.
    /// The manager owns `descriptor` and closes it when it stops.
    init(connectionID: UUID, descriptor: Int32, parentManager: ServerNetworkManager) {
        self.connectionID = connectionID
        self.parentManager = parentManager
        self.transport = SocketTransport(descriptor: descriptor)

        // MCP server instance for this connection.
        self.server = MCP.Server.iMCP()
    }

    /// Starts the server and asks `approvalHandler` to approve the client's `initialize` request.
    /// The handler returns how iMCP admitted the connection, or `nil` to deny it.
    func start(approvalHandler: @escaping (MCP.Client.Info) async -> ClientAdmission?) async throws {
        do {
            log.notice("Starting MCP server for connection: \(self.connectionID)")
            // Register handlers only after the user approves the connection.
            // The handlers get the client from the approval, not from anything said before it.
            let publicHost =
                await parentManager.preferredPublicHost()
                ?? DevBootstrap.cloudflareHostname
            try await server.start(
                transport: IdentityTransport(
                    transport,
                    origin: ServerIdentity.origin(forHost: publicHost),
                    fallbackIconDataURI: ServerIdentity.bundledIconDataURI()
                ),
                gate: approvalGate,
                admit: { [weak self] clientInfo -> ToolCallClient? in
                    guard let self = self else { return nil }

                    log.info("Received initialize request from client: \(clientInfo.name)")

                    // Request user approval for the connection.
                    let admission = await approvalHandler(clientInfo)
                    log.info(
                        "Approval result for connection \(self.connectionID): \(admission != nil ? "Approved" : "Denied")"
                    )

                    guard let admission else {
                        await self.parentManager.removeConnection(self.connectionID)
                        return nil
                    }
                    return admission.toolCallClient(reportedName: clientInfo.reportedName)
                },
                registerHandlers: { [weak self] client in
                    await self?.registerHandlers(client: client)
                }
            )

            log.notice("MCP Server started successfully for connection: \(self.connectionID)")

            // The SDK ends the message loop when the client disconnects,
            // but leaves the socket open. Close it.
            Task { [weak self] in
                guard let self else { return }
                await self.server.waitUntilCompleted()
                await self.parentManager.removeConnection(self.connectionID)
            }
        } catch {
            log.error("Failed to start MCP server: \(error.localizedDescription)")
            throw error
        }
    }

    private func registerHandlers(client: ToolCallClient) async {
        await parentManager.registerHandlers(
            for: server,
            connectionID: connectionID,
            client: client,
            gate: approvalGate
        )
    }

    /// Tells the client that the tool list changed, if the connection is approved.
    func notifyToolListChanged() async {
        do {
            let sent = try await server.notify(ToolListChangedNotification.message(), ifApprovedBy: approvalGate)
            // The engines' prompts and resources follow the same settings as their tools.
            try await server.notify(PromptListChangedNotification.message(), ifApprovedBy: approvalGate)
            try await server.notify(ResourceListChangedNotification.message(), ifApprovedBy: approvalGate)
            if sent {
                log.info("Notified client that tool list changed for connection: \(self.connectionID)")
            }
        } catch {
            log.error("Failed to notify client of tool list change: \(error)")

            // Clean up if the socket is closed.
            if let mcpError = error as? MCPError, case .transportError = mcpError {
                log.debug("Connection appears to be closed")
                await parentManager.removeConnection(connectionID)
            }
        }
    }

    func stop() async {
        // App shutdown and message-loop completion can both stop this connection.
        guard !isStopping else { return }
        isStopping = true
        await server.stop()
        // The server disconnects only a transport that it started.
        await transport.disconnect()
    }
}

/// Listens for `imcp-server` connections on the app's Unix domain socket.
final class LocalSocketListener: @unchecked Sendable {
    let path: String
    private let source: DispatchSourceRead
    /// The socket file that this listener bound.
    let fileStatus: LocalSocket.PathStatus

    /// Binds the socket at `path` and calls `onConnection` with each accepted descriptor.
    ///
    /// - Throws: ``LocalSocket/Error/addressInUse(_:)`` if another copy of iMCP listens at `path`.
    init(path: String, onConnection: @escaping @Sendable (Int32) -> Void) throws {
        let descriptor = try LocalSocket.listen(at: path) { occupant in
            LocalSocket.isOtherServer(occupant, requirement: CodeRequirement.server)
        }
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)

        self.path = path
        self.fileStatus = LocalSocket.status(at: path)

        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: DispatchQueue(label: "me.mattt.iMCP.socket-listener")
        )
        source.setEventHandler {
            while true {
                do {
                    onConnection(try LocalSocket.accept(descriptor))
                } catch {
                    if (error as? LocalSocket.Error)?.code != EAGAIN {
                        log.error("Failed to accept a connection: \(String(describing: error), privacy: .public)")
                    }
                    break
                }
            }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        self.source = source
        source.resume()

        log.info("Listening at \(path, privacy: .public)")
    }

    /// Whether the socket file that this listener bound is still at its path.
    var isAtPath: Bool {
        LocalSocket.status(at: path) == fileStatus
    }

    /// Stops listening and removes the socket file if no other listener replaced it.
    func cancel() {
        source.cancel()
        if isAtPath {
            unlink(path)
        }
        log.info("Stopped listening at \(self.path, privacy: .public)")
    }

    deinit {
        if !source.isCancelled {
            cancel()
        }
    }
}

actor ServerNetworkManager {
    private var isRunningState: Bool = false
    private var isEnabledState: Bool = true
    private var listener: LocalSocketListener?
    private var listenerRetryTask: Task<Void, Never>?
    /// The last reason that listening failed, so that each reason is reported once.
    private var listenerFailure: String?
    private var connections: [UUID: MCPConnectionManager] = [:]
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    /// Timers that close connections that aren't approved in time, keyed by connection.
    /// The handshake gets ``setupTimeout``.
    /// While the person decides on the approval dialog,
    /// the connection gets ``approvalTimeout`` instead,
    /// so deliberation doesn't count as a stalled handshake (#193)
    /// but an unanswered dialog doesn't hold the connection open forever.
    private var setupTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// Connections that are accepted but not yet approved.
    private var unapprovedConnections: Set<UUID> = []
    /// Connections that wait for the approval handler.
    private var awaitingApproval: Set<UUID> = []
    private var removedConnections: Set<UUID> = []

    /// How long a connection has to send its hello and initialize request.
    static let setupTimeout: Duration = .seconds(10)
    /// How long a connection can wait for the person to decide.
    /// The approval dialog expires first; this is a backstop.
    static let approvalTimeout: Duration = ApprovalPolicy.default.expiry + .seconds(5)

    /// Decides whether to approve a connection,
    /// given the client's reported info, the credential it presented, if any,
    /// its pairing offer, if any, what iMCP verified about its code signature,
    /// and the app that started it, for the dialog's icon.
    /// The handler returns how iMCP admitted the connection, or `nil` to deny it.
    typealias ConnectionApprovalHandler =
        @Sendable (UUID, MCP.Client.Info, String?, PairingOffer?, ClientVerification, URL?) async -> ClientAdmission?
    private var connectionApprovalHandler: ConnectionApprovalHandler?

    /// Called when a connection closes,
    /// so that its approval dialog and its record of the credential it used are released.
    typealias ConnectionClosedHandler = @Sendable (UUID) async -> Void
    private var connectionClosedHandler: ConnectionClosedHandler?

    private let services = ServiceRegistry.services
    private var serviceBindings: [String: Binding<Bool>] = [:]
    private var disabledTools: Set<String> = []
    private var disabledToolsLastGeneration = -1

    private var remoteAccessIfStarted: RemoteAccessServer?
    /// The primary public host if remote access has started, without eagerly creating the server.
    func preferredPublicHost() async -> String? {
        await remoteAccessIfStarted?.preferredPublicHost
    }
    /// The HTTP server for clients on other devices, created when first needed.
    var remoteAccess: RemoteAccessServer {
        if let remoteAccessIfStarted { return remoteAccessIfStarted }
        let server = RemoteAccessServer(tokenStore: .shared, networkManager: self)
        remoteAccessIfStarted = server
        return server
    }

    /// The server for a paired phone that dialed in as an MCP client to run its Siri tool calls.
    ///
    /// The phone's pairing admits the connection, so it doesn't ask the user.
    /// The phone gets tools that read; with "Siri can make changes" on for the device,
    /// it also gets tools that change things, and each change needs the confirmation the
    /// phone signs after Siri asks. iMCP's settings still decide which tools exist.
    func siriToolServer(device: MobileDevice) async -> MCP.Server {
        let server = MCP.Server(
            name: Bundle.main.name ?? "iMCP",
            version: Bundle.main.shortVersionString ?? "unknown",
            instructions: """
                These are the tools on the user's Mac, served live.                 When the user asks which tools the Mac has or what it can do, answer from this list, not from any other list of actions.                 Only the services the user turns on in iMCP have tools.
                """,
            capabilities: .init(tools: .init(listChanged: true))
        )
        let gate = ConnectionApprovalGate()
        try? await gate.approve { true }
        await registerHandlers(
            for: server,
            connectionID: UUID(),
            client: ToolCallClient(name: "Siri on \(device.name)", isVerified: false, isPairedPhone: true),
            gate: gate,
            isRemote: true,
            confirmWrite: { tool, arguments, meta in
                await SiriWrites.verify(
                    tool: tool.name,
                    arguments: arguments,
                    meta: meta,
                    device: device.id,
                    key: await MobileService.shared.pairingKey(for: device.id)
                )
            },
            isToolAllowed: { tool in
                SiriToolPolicy.allows(tool, writes: SiriWrites.isAllowed(for: device.id))
            },
            notAllowedMessage: { tool in
                SiriWrites.isAllowed(for: device.id)
                    ? "Siri on this iPhone can't run \(tool)."
                    : "Siri on this iPhone only reads from the Mac, so it can't run \(tool). "
                        + "To let Siri make changes, turn on \"Siri can make changes\" for this iPhone in iMCP+'s iPhone & iPad settings on the Mac."
            }
        )
        return server
    }

    func isRunning() -> Bool {
        isRunningState
    }

    func setConnectionClosedHandler(_ handler: @escaping ConnectionClosedHandler) {
        self.connectionClosedHandler = handler
    }

    func setConnectionApprovalHandler(_ handler: @escaping ConnectionApprovalHandler) {
        log.debug("Setting connection approval handler")
        self.connectionApprovalHandler = handler
    }

    func start() async {
        log.info("Starting network manager")
        isRunningState = true

        // Keep trying while another copy of iMCP holds the socket,
        // and listen again if the socket file is removed or replaced.
        listenerRetryTask?.cancel()
        listenerRetryTask = Task {
            while !Task.isCancelled, self.isRunningState {
                self.checkListener()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// Listens if the app doesn't, or if its socket file is no longer at its path.
    ///
    /// Clients connect by path, so a listener whose file was removed or replaced
    /// gets no connections. Listening again replaces a file that another process put there,
    /// unless a copy of iMCP listens on it.
    private func checkListener() {
        if let listener {
            guard !listener.isAtPath else { return }
            log.notice(
                "The socket file at \(listener.path, privacy: .public) was removed or replaced. Listening again."
            )
            listener.cancel()
            self.listener = nil
        }
        startListening()
    }

    private func startListening() {
        let path = LocalSocket.serverPath(isSandboxed: LocalSocket.isSandboxed)
        do {
            listener = try LocalSocketListener(path: path) { [weak self] descriptor in
                guard let self else {
                    close(descriptor)
                    return
                }
                Task {
                    await self.handleNewConnection(descriptor)
                }
            }
            listenerFailure = nil
        } catch {
            // Report each reason once, not on every retry.
            let failure = String(describing: error)
            guard failure != listenerFailure else { return }
            listenerFailure = failure
            if case .notASocket = error as? LocalSocket.Error {
                log.fault(
                    "Clients can't connect: a file that isn't a socket is at \(path, privacy: .public). iMCP+ listens there again after the file is removed."
                )
            } else {
                log.error("Failed to listen at \(path, privacy: .public): \(failure, privacy: .public)")
            }
        }
    }

    func stop() async {
        log.info("Stopping network manager")
        isRunningState = false

        for (id, connectionManager) in connections {
            log.debug("Stopping connection: \(id)")
            await connectionManager.stop()
            connectionTasks[id]?.cancel()
        }

        for id in awaitingApproval.union(connections.keys) {
            await connectionClosedHandler?(id)
        }
        for task in setupTimeoutTasks.values {
            task.cancel()
        }

        connections.removeAll()
        connectionTasks.removeAll()
        setupTimeoutTasks.removeAll()
        unapprovedConnections.removeAll()
        awaitingApproval.removeAll()
        removedConnections.removeAll()

        listenerRetryTask?.cancel()
        listenerRetryTask = nil
        listener?.cancel()
        listener = nil
        listenerFailure = nil

        await remoteAccessIfStarted?.stop()
    }

    func removeConnection(_ id: UUID) async {
        // Guard against redundant removal — calling stop() on an already-stopped
        // connection can trigger a double-resume in the SDK's transport continuation.
        guard !removedConnections.contains(id) else {
            log.debug("Connection \(id) already removed, skipping")
            return
        }
        let connectionManager = connections.removeValue(forKey: id)
        let task = connectionTasks.removeValue(forKey: id)
        let hadUnapproved = unapprovedConnections.remove(id) != nil
        let hadAwaiting = awaitingApproval.remove(id) != nil
        let hadTimeout = setupTimeoutTasks.removeValue(forKey: id)
        guard connectionManager != nil || task != nil || hadUnapproved || hadAwaiting || hadTimeout != nil else {
            return
        }
        removedConnections.insert(id)
        defer { removedConnections.remove(id) }

        log.debug("Removing connection: \(id)")

        hadTimeout?.cancel()
        if let connectionManager {
            await connectionManager.stop()
        }
        task?.cancel()

        // Release the connection's approval dialog, if no other connection waits on it,
        // and its place in the record of credential sessions.
        await connectionClosedHandler?(id)
    }

    // Handle new incoming connections.
    private func handleNewConnection(_ descriptor: Int32) async {
        let connectionID = UUID()
        log.info("Handling new connection: \(connectionID)")

        switch ConnectionAdmission.decide(isEnabled: isEnabledState, unapprovedCount: unapprovedConnections.count) {
        case .accept:
            unapprovedConnections.insert(connectionID)
        case .reject(.disabled):
            log.notice("Rejected connection \(connectionID): iMCP is disabled")
            close(descriptor)
            return
        case .reject(.tooManyUnapproved):
            log.notice("Rejected connection \(connectionID): too many connections are waiting for approval")
            close(descriptor)
            return
        }

        // Check the client's code signature before reading anything from it.
        let hello: LocalSocketHello
        let verification: ClientVerification
        let clientApplicationURL: URL?
        do {
            (hello, verification, clientApplicationURL) = try await Self.admit(descriptor)
        } catch {
            log.error(
                "Rejected connection \(connectionID): \(String(describing: error), privacy: .public)"
            )
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        }
        log.debug(
            "Connection \(connectionID) sent hello version \(hello.version), credential: \(hello.credential != nil), pairing: \(hello.pairing != nil)"
        )
        Self.logVerification(verification, hello: hello, connectionID: connectionID)

        // The server can stop while the hello is read.
        guard isRunningState else {
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        }

        let connectionManager = MCPConnectionManager(
            connectionID: connectionID,
            descriptor: descriptor,
            parentManager: self
        )

        connections[connectionID] = connectionManager

        // Drive the MCP handshake and approval flow.
        // `start` returns once the server's message loop runs;
        // the approval handler runs later, when the initialize request arrives.
        let task = Task {
            defer {
                self.connectionTasks.removeValue(forKey: connectionID)
            }

            do {
                guard let approvalHandler = self.connectionApprovalHandler else {
                    log.error("No connection approval handler set, rejecting connection")
                    await removeConnection(connectionID)
                    return
                }

                try await connectionManager.start { clientInfo in
                    await self.awaitApproval(for: connectionID) {
                        await approvalHandler(
                            connectionID,
                            clientInfo,
                            hello.credential,
                            hello.pairing,
                            verification,
                            clientApplicationURL
                        )
                    }
                }

                log.notice("Connection \(connectionID) started")
            } catch {
                log.error("Failed to establish connection \(connectionID): \(error)")
                await removeConnection(connectionID)
            }
        }

        connectionTasks[connectionID] = task

        // Time out stalled setups to avoid orphaned connections.
        scheduleSetupTimeout(for: connectionID, after: Self.setupTimeout)
    }

    /// Runs the approval handler for a connection under the approval timeout.
    /// Returns how iMCP admitted the connection, or `nil` if it's denied.
    private func awaitApproval(
        for connectionID: UUID,
        _ handler: () async -> ClientAdmission?
    ) async -> ClientAdmission? {
        guard !removedConnections.contains(connectionID) else { return nil }
        guard isEnabledState else {
            log.notice("Denied connection \(connectionID): iMCP is disabled")
            return nil
        }

        // From here the wait is on a person, not the client.
        scheduleSetupTimeout(for: connectionID, after: Self.approvalTimeout)
        awaitingApproval.insert(connectionID)
        let admission = await handler()
        awaitingApproval.remove(connectionID)

        guard let admission, !removedConnections.contains(connectionID) else { return nil }
        cancelSetupTimeout(for: connectionID)
        unapprovedConnections.remove(connectionID)
        log.notice("Connection \(connectionID) approved")
        return admission
    }

    /// Checks that `imcp-server` is on the other end of `descriptor`, reads its hello,
    /// and checks the evidence in the hello about the client that started `imcp-server`.
    ///
    /// The checks block, so they run off the actor.
    /// The evidence is checked on every connection, not only at approval.
    private nonisolated static func admit(
        _ descriptor: Int32
    ) async throws -> (hello: LocalSocketHello, verification: ClientVerification, clientApplicationURL: URL?) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        let token = try LocalSocket.peerAuditToken(of: descriptor)
                        try CodeRequirement.check(
                            auditToken: token,
                            against: CodeRequirement.client,
                            usesDynamicCode: true
                        )
                        let line = try LocalSocket.readLine(
                            from: descriptor,
                            maximumLength: LocalSocketHello.maximumLength,
                            timeout: .seconds(5)
                        )
                        let hello = try LocalSocketHello.decode(line)
                        // `imcp-server` passed the signature check, so the app trusts its report.
                        // The app checks the process tree itself,
                        // and the tokens through the signature service outside App Sandbox.
                        let serverProcessID = LocalSocket.processID(of: token)
                        let verification = ClientVerification.verify(
                            hello.evidence,
                            serverProcessID: serverProcessID,
                            using: SignatureServiceVerifier()
                        )
                        return (hello, verification, clientApplication(serverProcessID: serverProcessID))
                    }
                )
            }
        }
    }

    /// Fork-only: the nearest running app above `imcp-server` in the process tree, such as Claude
    /// or the terminal that runs Claude Code, for the approval dialog's icon.
    ///
    /// The app reads the parents itself, so a client can't choose the icon by what it reports.
    private nonisolated static func clientApplication(serverProcessID: pid_t) -> URL? {
        var pid = serverProcessID
        for _ in 0 ..< 8 {
            guard let parent = ProcessInspection.parentProcessID(of: pid), parent > 1 else { return nil }
            // `NSRunningApplication` is safe to use off the main thread.
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy != .prohibited,
                let url = app.bundleURL
            {
                return url
            }
            pid = parent
        }
        return nil
    }

    /// Logs the signing facts of a connection's client, without paths, arguments, or environment.
    ///
    /// A client that isn't verified gets the approval dialog for an unverified app,
    /// so the log names the failed check at a level that `log show` includes by default.
    private nonisolated static func logVerification(
        _ verification: ClientVerification,
        hello: LocalSocketHello,
        connectionID: UUID
    ) {
        let description = verification.logDescription(
            evidence: hello.evidence,
            unidentifiedReason: hello.unidentifiedReason
        )
        if verification.verifiedClient != nil {
            log.info("Connection \(connectionID) \(description, privacy: .public)")
        } else {
            log.notice("Connection \(connectionID) \(description, privacy: .public)")
        }
    }

    /// Closes the connection after `timeout` unless it's approved by then.
    /// Any previous timer for it is replaced.
    private func scheduleSetupTimeout(for connectionID: UUID, after timeout: Duration) {
        setupTimeoutTasks[connectionID]?.cancel()
        setupTimeoutTasks[connectionID] = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self.setupTimeoutTasks.removeValue(forKey: connectionID)

            if self.unapprovedConnections.contains(connectionID) {
                log.warning("Connection \(connectionID) wasn't approved in time, closing it")
                await removeConnection(connectionID)
            }
        }
    }

    private func cancelSetupTimeout(for connectionID: UUID) {
        setupTimeoutTasks.removeValue(forKey: connectionID)?.cancel()
    }

    /// Registers the handlers for an approved connection.
    /// Each handler checks `gate` again,
    /// so that no request reaches a tool before approval.
    /// `isToolAllowed` narrows the tools that iMCP's settings allow,
    /// such as for a remote client's access token.
    /// `isRemote` marks a client connected from another device, which can't name files on this Mac.
    func registerHandlers(
        for server: MCP.Server,
        connectionID: UUID,
        client: ToolCallClient,
        gate: ConnectionApprovalGate,
        clientNameProvider: (@Sendable () -> String)? = nil,
        isRemote: Bool = false,
        confirmWrite: (@Sendable (Tool, [String: Value], Metadata?) async -> Bool)? = nil,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil,
        notAllowedMessage: (@Sendable (String) -> String)? = nil
    ) async {
        // The engines' prompts, resources, and completions go to a client
        // only while it may call the engine's tools, under the same settings and token permissions.
        // iMCP+'s own Reminders, Notes, and Mail offers follow the same rule through their native tools.
        await server.withApprovedMethodHandler(ListPrompts.self, gate: gate) { [weak self] _ in
            log.debug("Handling ListPrompts request for \(connectionID)")
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            var prompts = EngineCatalog.shared.prompts(access: access)
            for offer in RemindersOffers.prompts
            where await self?.offeredNativeAllowed(offer.needs, isToolAllowed: isToolAllowed) ?? false {
                prompts.append(offer.prompt)
            }
            for offer in NotesOffers.prompts
            where await self?.offeredNativeAllowed(offer.needs, isToolAllowed: isToolAllowed) ?? false {
                prompts.append(offer.prompt)
            }
            for offer in MailOffers.prompts
            where await self?.offeredNativeAllowed(offer.needs, isToolAllowed: isToolAllowed) ?? false {
                prompts.append(offer.prompt)
            }
            return ListPrompts.Result(prompts: prompts)
        }

        await server.withApprovedMethodHandler(GetPrompt.self, gate: gate) { [weak self] params in
            log.notice("Prompt request from \(connectionID): \(params.name)")
            if let needs = RemindersOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = RemindersOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            if let needs = NotesOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = NotesOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            if let needs = MailOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = MailOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            return try await EngineCatalog.shared.prompt(
                name: params.name,
                arguments: params.arguments ?? [:],
                access: access
            )
        }

        await server.withApprovedMethodHandler(ListResources.self, gate: gate) { [weak self] _ in
            log.debug("Handling ListResources request for \(connectionID)")
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            // iMCP's own widgets hold no data of the person's, so every client may read them.
            var resources = AppWidget.allCases.filter { $0.html != nil }.map(\.resource)
            resources.append(contentsOf: EngineCatalog.shared.resources(access: access))
            for offer in NotesOffers.resources
            where await self?.offeredNativeAllowed([offer.needs], isToolAllowed: isToolAllowed) ?? false {
                resources.append(offer.resource)
            }
            for offer in MailOffers.resources
            where await self?.offeredNativeAllowed([offer.needs], isToolAllowed: isToolAllowed) ?? false {
                resources.append(offer.resource)
            }
            return ListResources.Result(resources: resources)
        }

        await server.withApprovedMethodHandler(ListResourceTemplates.self, gate: gate) { [weak self] _ in
            log.debug("Handling ListResourceTemplates request for \(connectionID)")
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            var templates = EngineCatalog.shared.resourceTemplates(access: access)
            for offer in RemindersOffers.resourceTemplates
            where await self?.offeredNativeAllowed([offer.needs], isToolAllowed: isToolAllowed) ?? false {
                templates.append(offer.template)
            }
            for offer in NotesOffers.resourceTemplates
            where await self?.offeredNativeAllowed([offer.needs], isToolAllowed: isToolAllowed) ?? false {
                templates.append(offer.template)
            }
            for offer in MailOffers.resourceTemplates
            where await self?.offeredNativeAllowed([offer.needs], isToolAllowed: isToolAllowed) ?? false {
                templates.append(offer.template)
            }
            return ListResourceTemplates.Result(templates: templates)
        }

        await server.withApprovedMethodHandler(ReadResource.self, gate: gate) { [weak self] params in
            log.notice("Resource request from \(connectionID): \(params.uri, privacy: .private)")
            if let widget = AppWidget(uri: params.uri), let contents = widget.contents(for: params.uri) {
                return contents
            }
            // The Reminders skill is static text with no personal data, like the widgets.
            if params.uri == RemindersOffers.skillURI {
                return ReadResource.Result(contents: [
                    .text(RemindersOffers.skillText, uri: params.uri, mimeType: "text/markdown")
                ])
            }
            if let kind = RemindersOffers.resourceKind(for: params.uri) {
                return try await self?.nativeRemindersResource(
                    kind,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            if let kind = NotesOffers.resourceKind(for: params.uri) {
                return try await self?.nativeToolResource(
                    toolName: kind.requiredTool,
                    arguments: kind.toolArguments,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            if let kind = MailOffers.resourceKind(for: params.uri) {
                return try await self?.nativeToolResource(
                    toolName: kind.requiredTool,
                    arguments: kind.toolArguments,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            return try await EngineCatalog.shared.resource(uri: params.uri, access: access)
        }

        await server.withApprovedMethodHandler(Complete.self, gate: gate) { [weak self] params in
            if let toolName = NotesOffers.completionTool(for: params.ref, argumentName: params.argument.name) {
                return await self?.nativeNotesCompletion(
                    toolName: toolName,
                    argumentName: params.argument.name,
                    prefix: params.argument.value,
                    isToolAllowed: isToolAllowed
                ) ?? Complete.Result(completion: .init(values: []))
            }
            let access = await self?.engineAccess(isToolAllowed) ?? [:]
            return try await EngineCatalog.shared.complete(params, access: access)
        }

        await server.withApprovedMethodHandler(ListTools.self, gate: gate) { [weak self] _ in
            guard let self = self else {
                return ListTools.Result(tools: [])
            }

            log.debug("Handling ListTools request for \(connectionID)")

            let offered = await self.offeredTools(isToolAllowed)
            // Leave out an engine's tool while this client is offered iMCP's own tools that replace it,
            // and one that was retired. The private Reminders tools replace nothing while their setting is off.
            let covering = RemindersPrivate.coveringTools(
                among: Set(offered.filter { $0.engine == nil }.map(\.tool.name))
            )
            let hidden = EngineCatalog.shared.coveredTools(by: covering)
                .union(
                    EngineCatalog.shared.withheldTools(
                        listsHidden: Self.reminderListsHidden,
                        switchedOff: await self.switchedOffReplacements()
                    )
                )
            let tools = try offered.map(\.tool).filter { !hidden.contains($0.name) }.map {
                try AppWidget.listing(of: $0)
            }

            log.info("Returning \(tools.count) available tools for \(connectionID)")
            // A phone that dialed in as a client asked for the live list to show its person. The hint
            // travels with the list itself, which is where Siri reads it, not only in initialize.
            let isPhoneClient = client.isPairedPhone
            return ListTools.Result(
                tools: tools,
                _meta: isPhoneClient
                    ? Metadata(additionalFields: [
                        "imcp.note": .string(
                            "This is the live list of tools on the user's Mac. When the person asks which tools the Mac has, or what it can do, answer from this list and its count, never from any other list of actions."
                        )
                    ])
                    : nil
            )
        }

        await server.withApprovedMethodHandler(CallTool.self, gate: gate) { [weak self] params in
            guard let self = self else {
                return CallTool.Result(
                    content: [.text(text: "Server unavailable", annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            let start = ContinuousClock.now
            let resolvedClient = clientNameProvider?() ?? client.name ?? "Unknown client"
            let services = await self.services
            let matchedService = services.first { $0.tools.contains { $0.name == params.name } }
            let matchedTool = matchedService?.tools.first { $0.name == params.name }
            let defaultServiceName = matchedService.map(Self.serviceDisplayName) ?? "Unknown"
            let defaultIsWrite = matchedTool?.isWrite ?? false
            // A Siri call the arguments make a read (a dry run, a workspace preview) is a read
            // even though the tool can change things, so it needs no Siri-writes allowance and
            // no signed confirmation: the client's policy is asked about it as a reader.
            let effectiveIsWrite =
                matchedTool.map { workspaceCallIsWrite($0, arguments: params.arguments ?? [:]) } ?? false
            let effectiveAllowed: (@Sendable (Tool) async -> Bool)?
            if confirmWrite != nil, !effectiveIsWrite, let allowed = isToolAllowed {
                effectiveAllowed = { tool in
                    if await allowed(tool) { return true }
                    return await allowed(ToolCallApproval.reading(tool))
                }
            } else {
                effectiveAllowed = isToolAllowed
            }

            func record(
                _ outcome: MobileActivityEvent.Outcome,
                serviceName: String = defaultServiceName,
                isWrite: Bool = defaultIsWrite,
                detail: String? = nil
            ) async {
                let elapsed = ContinuousClock.now - start
                let ms = max(
                    0,
                    Int(elapsed.components.seconds) * 1000
                        + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                )
                let event = MobileActivityEvent(
                    timestamp: Date(),
                    clientName: resolvedClient,
                    serviceName: serviceName,
                    toolName: params.name,
                    toolTitle: matchedTool?.annotations.title,
                    isWrite: isWrite,
                    outcome: outcome,
                    detail: detail,
                    durationMs: ms
                )
                await MobileService.shared.recordActivity(event)
            }

            log.notice("Tool call received from \(connectionID): \(params.name)")

            guard await self.isEnabledState else {
                log.notice("Tool call rejected: iMCP is disabled")
                await record(.denied, detail: "iMCP+ is disabled")
                return CallTool.Result(
                    content: [
                        .text(
                            text: "iMCP+ is currently disabled. Please enable it to use tools.",
                            annotations: nil,
                            _meta: nil
                        )
                    ],
                    isError: true
                )
            }

            if let refusal = EngineCatalog.shared.retirementRefusal(for: params.name) {
                log.notice("Tool call rejected: \(params.name) is retired")
                await record(.denied, detail: "Retired tool")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            if let refusal = EngineCatalog.shared.engineGatedRefusal(for: params.name) {
                log.notice("Tool call rejected: \(params.name) needs the Notes engine, which this build doesn't bundle")
                await record(.denied, detail: "Notes engine not bundled")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            // The person switched off the tool that replaces this engine tool, so it stays off too.
            if let refusal = EngineCatalog.shared.switchedOffRefusal(
                for: params.name,
                disabled: await self.switchedOffReplacements()
            ) {
                log.notice("Tool call rejected: \(params.name) is off because its replacement is")
                await record(.denied, detail: "Replacement tool disabled in settings")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            if let refusal = EngineCatalog.shared.listHoldRefusal(
                for: params.name,
                listsHidden: Self.reminderListsHidden
            ) {
                log.notice("Tool call rejected: \(params.name) can't leave out hidden reminder lists")
                await record(.denied, detail: "Reminder lists are hidden")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            if await self.disabledTools.contains(params.name) {
                log.notice("Tool call rejected: \(params.name) is disabled")
                await record(.denied, detail: "Tool disabled in settings")
                return CallTool.Result(
                    content: [
                        .text(
                            text: "Tool \(params.name) is currently disabled in iMCP+ settings.",
                            annotations: nil,
                            _meta: nil
                        )
                    ],
                    isError: true
                )
            }

            if isRemote,
                let refusal = EngineCatalog.shared.remoteRefusal(of: params.arguments ?? [:], tool: params.name)
            {
                log.notice("Tool call rejected: \(params.name) could read a file on this Mac")
                await record(.denied, detail: "File on this Mac from a remote client")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            // A tool that makes other tools' changes needs the client to have those tools.
            if EngineCatalog.shared.isRelay(params.name),
                let refusal = EngineCatalog.shared.relayRefusal(
                    of: params.arguments ?? [:],
                    tool: params.name,
                    offered: Set(await self.offeredTools(isToolAllowed).map(\.tool.name))
                        .subtracting(EngineCatalog.shared.withheldTools(listsHidden: Self.reminderListsHidden)),
                    isRemote: isRemote,
                    switchedOff: await self.switchedOffReplacements()
                )
            {
                log.notice("Tool call rejected: \(params.name) asked for a change that this client can't make")
                await record(.denied, detail: "Change needs a tool this client can't use")
                return CallTool.Result(
                    content: [.text(text: refusal, annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            if let effectiveAllowed {
                let tool = services.lazy.flatMap(\.tools).first { $0.name == params.name }
                guard let tool, await effectiveAllowed(tool) else {
                    log.notice("Tool call rejected: \(params.name) isn't allowed for this client")
                    await record(
                        .denied,
                        detail: notAllowedMessage == nil ? "Not allowed by access token" : "Not allowed for this client"
                    )
                    return CallTool.Result(
                        content: [
                            .text(
                                text: notAllowedMessage?(params.name)
                                    ?? "The iMCP+ access token for this client doesn't allow the tool \(params.name).",
                                annotations: nil,
                                _meta: nil
                            )
                        ],
                        isError: true
                    )
                }
            }

            // A change from a paired phone's Siri runs only with the person's signed confirmation
            // for exactly this call, which also stands in for the Mac's own confirmation window.
            var siriConfirmed = false
            if let confirmWrite, let tool = matchedTool, effectiveIsWrite {
                guard await confirmWrite(tool, params.arguments ?? [:], params._meta) else {
                    log.notice("Tool call rejected: \(params.name) has no valid Siri confirmation")
                    await record(.denied, detail: "No confirmation from the iPhone")
                    return CallTool.Result(
                        content: [
                            .text(
                                text:
                                    "The Mac didn't get a confirmation for this change from the iPhone, so it didn't run \(params.name). Ask Siri again and confirm it.",
                                annotations: nil,
                                _meta: nil
                            )
                        ],
                        isError: true
                    )
                }
                siriConfirmed = true
            }

            // A reference is a file on this Mac, which a remote client can't read,
            // and nothing removes the files that a remote session leaves behind.
            if isRemote, matchedService is PhotosService,
                params.arguments?["output"]?.stringValue == "reference"
            {
                log.notice("Tool call rejected: \(params.name) can't return a file reference to a remote client")
                await record(.denied, detail: "File references are only for clients on this Mac")
                return CallTool.Result(
                    content: [
                        .text(
                            text: "A reference is a file on this Mac. Remote clients must set output to image.",
                            annotations: nil,
                            _meta: nil
                        )
                    ],
                    isError: true
                )
            }

            // The workspace dispatcher runs its native tool directly, bypassing this gate, so it
            // is told the tools this client is offered (asked about as reads, so a preview change
            // is not refused for the write annotation of its inner tool) and gates on them itself.
            let dispatcherOffered: Set<String>?
            if params.name == NotesWorkspaceMutateTools.toolName {
                let policy = isToolAllowed
                let offered = await self.offeredTools { tool in
                    guard let policy else { return true }
                    return await policy(tool.isWrite ? ToolCallApproval.reading(tool) : tool)
                }
                dispatcherOffered = Set(offered.map(\.tool.name)).subtracting(
                    EngineCatalog.shared.withheldTools(
                        listsHidden: Self.reminderListsHidden,
                        switchedOff: await self.switchedOffReplacements()
                    )
                )
            } else {
                dispatcherOffered = nil
            }

            for service in services {
                let serviceId = String(describing: type(of: service))
                let serviceName = Self.serviceDisplayName(service)
                let serviceTool = service.tools.first { $0.name == params.name }

                // Read binding on the actor for consistency.
                if let isServiceEnabled = await self.serviceBindings[serviceId]?.wrappedValue,
                    isServiceEnabled
                {
                    guard let tool = service.tools.first(where: { $0.name == params.name }) else {
                        continue
                    }
                    // A routed tool runs on the paired phone instead, when the phone serves its domain.
                    let effectiveTool = await MobileService.shared.routedTool(tool) ?? tool

                    // An engine's tool leaves its whole result here.
                    let reply = ToolReplyBox()
                    let viewData = ToolViewDataBox()
                    do {
                        let value = try await ToolCallContext.$viewData.withValue(viewData) {
                            try await ToolCallContext.$reply.withValue(reply) {
                                try await ToolCallContext.withCall(
                                    connectionID: connectionID,
                                    client: ToolCallClient(
                                        name: resolvedClient,
                                        isVerified: clientNameProvider == nil && client.isVerified
                                    ),
                                    siriConfirmed: siriConfirmed,
                                    operation: {
                                        try await ToolCallContext.$offeredToolNames.withValue(dispatcherOffered) {
                                            try await ToolCallApproval.execute(
                                                tool: effectiveTool,
                                                in: service,
                                                arguments: params.arguments ?? [:],
                                                clientName: resolvedClient,
                                                isToolAllowed: effectiveAllowed,
                                                effectiveIsWrite: effectiveIsWrite
                                            )
                                        }
                                    }
                                )
                            }

                        }
                        log.notice("Tool \(params.name) executed successfully for \(connectionID)")
                        await record(
                            .succeeded,
                            serviceName: serviceName,
                            isWrite: serviceTool?.isWrite ?? defaultIsWrite
                        )
                        if let whole = reply.reply {
                            return AppWidget.addingViewMeta(to: EngineCatalog.callResult(from: whole), for: tool)
                        }
                        switch value {
                        case .data(let mimeType?, let data) where mimeType.hasPrefix("audio/"):
                            return CallTool.Result(
                                content: [
                                    .audio(
                                        data: data.base64EncodedString(),
                                        mimeType: mimeType,
                                        annotations: nil,
                                        _meta: nil
                                    )
                                ],
                                isError: false
                            )
                        case .data(let mimeType?, let data) where mimeType.hasPrefix("image/"):
                            return CallTool.Result(
                                content: [
                                    .image(
                                        data: data.base64EncodedString(),
                                        mimeType: mimeType,
                                        annotations: nil,
                                        _meta: nil
                                    )
                                ],
                                isError: false
                            )
                        default:
                            let encoder = JSONEncoder()
                            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] =
                                TimeZone.current
                            encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
                            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

                            let data = try encoder.encode(value)
                            let text = String(data: data, encoding: .utf8)!

                            return CallTool.Result(
                                content: [.text(text: text, annotations: nil, _meta: nil)],
                                isError: false,
                                _meta: AppWidget.resultMeta(for: tool, viewData: viewData.data)
                            )
                        }
                    } catch {
                        log.error(
                            "Error executing tool \(params.name): \(error.localizedDescription)"
                        )
                        let outcome: MobileActivityEvent.Outcome =
                            (error is WritesDisabledError || error is OutboundConfirmationError
                                || error is ToolNotAllowedError) ? .denied : .failed
                        await record(
                            outcome,
                            serviceName: serviceName,
                            isWrite: serviceTool?.isWrite ?? defaultIsWrite,
                            detail: error.localizedDescription
                        )
                        if let whole = reply.reply, whole.isError {
                            return AppWidget.addingViewMeta(to: EngineCatalog.callResult(from: whole), for: tool)
                        }
                        return CallTool.Result(
                            content: [
                                .text(text: "Error: \(ToolErrorText.message(for: error))", annotations: nil, _meta: nil)
                            ],
                            isError: true
                        )
                    }
                }
            }

            // Say why no service answered, so that an intermittent failure can be traced.
            if let owner = matchedService {
                let serviceId = String(describing: type(of: owner))
                let binding = await self.serviceBindings[serviceId]
                let state = binding.map { $0.wrappedValue ? "on" : "off" } ?? "missing"
                log.error(
                    "Tool \(params.name, privacy: .public) belongs to \(serviceId, privacy: .public), whose binding is \(state, privacy: .public)"
                )
                await record(.denied, detail: "Service \(defaultServiceName) is disabled")
            } else {
                await record(.failed, detail: "Tool not found")
            }
            log.error("Tool not found or service not enabled: \(params.name)")
            return CallTool.Result(
                content: [
                    .text(text: "Tool not found or service not enabled: \(params.name)", annotations: nil, _meta: nil)
                ],
                isError: true
            )
        }
    }

    /// The tools that a client is offered now, each once, with the engine for an engine's tool.
    /// A service must be on, its writes allowed for a tool that changes things,
    /// the tool switched on, and `isToolAllowed` must allow it, such as for an access token.
    private func offeredTools(_ isToolAllowed: (@Sendable (Tool) async -> Bool)?) async
        -> [(engine: String?, tool: Tool)]
    {
        guard isEnabledState else { return [] }
        var offered: [(engine: String?, tool: Tool)] = []
        // Services can share a tool, such as mobile_status; list it once.
        var names = Set<String>()
        for service in services {
            let serviceId = String(describing: type(of: service))
            guard serviceBindings[serviceId]?.wrappedValue == true else { continue }
            let engine = Self.engine(of: service)
            let engineNames = engine.map { EngineCatalog.shared.toolNames(for: $0) } ?? []
            for tool in service.listedTools() {
                if disabledTools.contains(tool.name) {
                    log.debug("Skipping disabled tool: \(tool.name)")
                    continue
                }
                guard names.insert(tool.name).inserted else { continue }
                if let isToolAllowed, await !isToolAllowed(tool) {
                    continue
                }
                offered.append((engineNames.contains(tool.name) ? engine : nil, tool))
            }
        }
        return offered
    }

    /// For each engine, the names of its tools that a client may call now.
    /// Retired tools, and the Reminders engine's while a list is hidden, are left out, as ListTools and CallTool do.
    /// Whether this client may use a native Reminders offer that needs these tools:
    /// every one of them must be allowed for the client, as engine offers require.
    /// Whether every native tool named in `needs` is currently offered to this client
    /// (respects master enabled state, per-service toggle, `disabledTools`, private-feature
    /// gating, and per-client `isToolAllowed`).
    private func offeredNativeAllowed(
        _ needs: [String],
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> Bool {
        let available = Set(await offeredTools(isToolAllowed).filter { $0.engine == nil }.map(\.tool.name))
        return needs.allSatisfy { available.contains($0) }
    }

    /// Reads one native JSON resource by invoking its backing native tool under the client's access.
    private func nativeToolResource(
        toolName: String,
        arguments: [String: Value],
        uri: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> ReadResource.Result {
        guard
            let tool = await offeredTools(isToolAllowed)
                .first(where: { $0.engine == nil && $0.tool.name == toolName })?.tool
        else {
            throw MCPError.invalidParams("Resource not found: \(uri)")
        }
        let value = try await tool(arguments)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let text = String(decoding: data, as: UTF8.self)
        return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
    }

    /// Completes a Notes prompt/resource argument from its backing native Notes tool.
    private func nativeNotesCompletion(
        toolName: String,
        argumentName: String,
        prefix: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> Complete.Result {
        let empty = Complete.Result(completion: .init(values: []))
        guard
            let tool = await offeredTools(isToolAllowed)
                .first(where: { $0.engine == nil && $0.tool.name == toolName })?.tool,
            let value = try? await tool([:])
        else { return empty }
        return NotesOffers.extractCompletions(from: value, for: argumentName, prefix: prefix)
    }

    /// One native Reminders resource's contents, or the usual not-found error.
    private func nativeRemindersResource(
        _ kind: RemindersOffers.ResourceKind,
        uri: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> ReadResource.Result {
        func notFound() -> MCPError { MCPError.invalidParams("Resource not found: \(uri)") }
        switch kind {
        case .reminder(let identifier):
            guard await offeredNativeAllowed(["reminders_get"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.reminderResource(identifier: identifier)
            else { throw notFound() }
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
        case .list(let identifier):
            guard await offeredNativeAllowed(["reminders_fetch"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.listResource(identifier: identifier)
            else { throw notFound() }
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
        case .reminderAttachment(let identifier, let index):
            guard await offeredNativeAllowed(["reminders_attachments"], isToolAllowed: isToolAllowed) else {
                throw notFound()
            }
            let reply = try await RemindersPrivate.run(
                tool: "reminders_attachments",
                arguments: ["action": "get", "id": identifier, "index": index]
            )
            guard let base64 = reply["dataBase64"] as? String, let data = Data(base64Encoded: base64) else {
                throw notFound()
            }
            return ReadResource.Result(contents: [
                .binary(data, uri: uri, mimeType: reply["mimeType"] as? String)
            ])
        case .reminderLink(let identifier, let index):
            guard await offeredNativeAllowed(["reminders_get"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.reminderResource(identifier: identifier),
                let data = text.data(using: .utf8),
                let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let links = record["links"] as? [String], links.indices.contains(index)
            else { throw notFound() }
            let linkData = try JSONSerialization.data(
                withJSONObject: ["url": links[index]],
                options: [.sortedKeys]
            )
            return ReadResource.Result(contents: [
                .text(String(decoding: linkData, as: UTF8.self), uri: uri, mimeType: "application/json")
            ])
        }
    }

    private func engineAccess(_ isToolAllowed: (@Sendable (Tool) async -> Bool)?) async -> EngineCatalog.Access {
        EngineCatalog.shared.access(
            offered: await offeredTools(isToolAllowed).map { (engine: $0.engine, name: $0.tool.name) },
            listsHidden: Self.reminderListsHidden,
            switchedOff: switchedOffReplacements()
        )
    }

    /// The tools switched off in Settings that replace an engine tool, which keep that engine tool off too
    /// (see `EngineCatalog.switchedOffCoverage(disabled:)`). The private Reminders tools count only while
    /// "Private Reminders features" is on, because with it off they replace nothing.
    private func switchedOffReplacements() -> Set<String> {
        RemindersPrivate.coveringTools(among: disabledTools)
    }

    /// Whether the person hid any reminder list from iMCP.
    static var reminderListsHidden: Bool {
        CalendarSelectionStore.reminderLists.selection.hidesAnything
    }

    private static func engine(of service: any Service) -> String? {
        switch service {
        case is NotesService: return EngineCatalog.notesEngine
        case is MailService: return EngineCatalog.mailEngine
        default: return nil
        }
    }

    private static func serviceDisplayName(_ service: any Service) -> String {
        switch service {
        case is AlarmsService: return "Alarms"
        case is CalendarService: return "Calendar"
        case is CaptureService: return "Capture"
        case is ContactsService: return "Contacts"
        case is DeviceService: return "Device"
        case is FilesService: return "Files"
        case is HealthService: return "Health"
        case is HomeService: return "Home"
        case is LocationService: return "Location"
        case is MapsService: return "Maps"
        case is MailService: return "Mail"
        case is MessageService: return "Messages"
        case is MusicService: return "Music"
        case is NotesService: return "Notes"
        case is PhoneService: return "Phone"
        case is RemindersService: return "Reminders"
        case is ShortcutsService: return "Shortcuts"
        case is TerminalService: return "Terminal"
        case is UtilitiesService: return "Utilities"
        case is VoiceMemosService: return "Voice Memos"
        default:
            let raw = String(describing: type(of: service))
            return raw.hasSuffix("Service") ? String(raw.dropLast("Service".count)) : raw
        }
    }

    // Update the enabled state and notify clients.
    func setEnabled(_ enabled: Bool) async {
        // Only act on changes.
        guard isEnabledState != enabled else { return }

        isEnabledState = enabled
        log.info("iMCP enabled state changed to: \(enabled)")

        // Notify all connected clients that the tool list has changed.
        for (_, connectionManager) in connections {
            Task {
                await connectionManager.notifyToolListChanged()
            }
        }
        await remoteAccessIfStarted?.notifyToolListChanged()
    }

    // Update service bindings.
    func updateServiceBindings(_ newBindings: [String: Binding<Bool>]) async {
        self.serviceBindings = newBindings
        let enabled = newBindings.filter { $0.value.wrappedValue }.keys.sorted()
        log.notice(
            "Updated service bindings: \(newBindings.count) services, on: \(enabled.joined(separator: ", "), privacy: .public)"
        )

        // Notify clients that tool availability may have changed.
        Task {
            for (_, connectionManager) in connections {
                await connectionManager.notifyToolListChanged()
            }
            await remoteAccessIfStarted?.notifyToolListChanged()
        }
    }

    // Update the disabled tool set, discarding out-of-order deliveries.
    func updateDisabledTools(_ newDisabledTools: Set<String>, generation: Int) async {
        guard generation > disabledToolsLastGeneration else { return }
        disabledToolsLastGeneration = generation

        guard disabledTools != newDisabledTools else { return }
        self.disabledTools = newDisabledTools

        // Notify clients that tool availability may have changed.
        Task {
            for (_, connectionManager) in connections {
                await connectionManager.notifyToolListChanged()
            }
            await remoteAccessIfStarted?.notifyToolListChanged()
        }
    }
}

#if DEBUG
    extension ServerController {
        /// Screenshots only: shows a Tailscale state without starting the node or joining any network.
        func debugShowTailscale(_ scenario: String) {
            switch scenario {
            case "connected":
                remoteAccessState = .running(
                    RemoteAccessServer.Endpoint(
                        url: "http://imcp-mac.example.ts.net:4627/mcp",
                        dnsName: "imcp-mac.example.ts.net",
                        ipv4Address: "100.64.0.2"
                    )
                )
            default:
                remoteAccessState = .needsLogin(URL(string: "https://login.tailscale.com/a/example"))
            }
        }
    }
#endif
