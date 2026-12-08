import Foundation
import Observation

/// A macOS permission that an engine in iMCP Helper needs.
/// macOS credits what the helper does to the app that contains it,
/// so iMCP checks and asks for these itself.
enum EnginePermission: Hashable {
    case fullDiskAccess
    case reminders
    case speechRecognition
    case automation(AutomationTarget)

    /// An app that iMCP controls with Apple events.
    enum AutomationTarget: String {
        case notes = "com.apple.Notes"
        case reminders = "com.apple.reminders"
        case mail = "com.apple.mail"

        var appName: String {
            switch self {
            case .notes: "Notes"
            case .reminders: "Reminders"
            case .mail: "Mail"
            }
        }
    }

    var name: String {
        switch self {
        case .fullDiskAccess: "Full Disk Access"
        case .reminders: "Reminders"
        case .speechRecognition: "Speech Recognition"
        case .automation(let target): "\(target.appName) Automation"
        }
    }

    /// The Privacy & Security pane that lists the permission.
    var settingsURL: URL {
        let anchor =
            switch self {
            case .fullDiskAccess: "Privacy_AllFiles"
            case .reminders: "Privacy_Reminders"
            case .speechRecognition: "Privacy_SpeechRecognition"
            case .automation: "Privacy_Automation"
            }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

enum PermissionState: Equatable {
    case granted
    case denied
    case notDetermined
    /// macOS answers for Automation only while the app being controlled runs.
    case notChecked

    /// What `AEDeterminePermissionToAutomateTarget` returned, or nil for another failure.
    init?(automationStatus status: OSStatus) {
        switch status {
        case 0: self = .granted
        case -1743: self = .denied  // errAEEventNotPermitted
        case -1744: self = .notDetermined  // errAEEventWouldRequireUserConsent
        case -600: self = .notChecked  // procNotFound
        default: return nil
        }
    }

    var text: String {
        switch self {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        case .notChecked: "Not checked"
        }
    }
}

/// The engines that iMCP Helper runs, each of which adds tools to a service.
enum HelperEngine: String, CaseIterable {
    case notes
    case reminders
    case mail

    /// The permissions that the engine needs, in the order Settings lists them.
    var permissions: [EnginePermission] {
        switch self {
        case .notes: [.fullDiskAccess, .automation(.notes), .speechRecognition]
        case .reminders: [.fullDiskAccess, .reminders, .automation(.reminders)]
        case .mail: [.fullDiskAccess, .automation(.mail)]
        }
    }

    /// The service the engine adds tools to, as Settings names it.
    var serviceName: String {
        switch self {
        case .notes: "Notes"
        case .reminders: "Reminders"
        case .mail: "Mail"
        }
    }

    /// What `engines` need together, each permission once: Full Disk Access first, then the engines'
    /// Automation in engine order, then the rest.
    static func permissions(for engines: [HelperEngine]) -> [EnginePermission] {
        var seen = Set<EnginePermission>()
        let all = engines.flatMap(\.permissions).filter { seen.insert($0).inserted }
        func rank(_ permission: EnginePermission) -> Int {
            switch permission {
            case .fullDiskAccess: 0
            case .automation: 1
            case .reminders, .speechRecognition: 2
            }
        }
        // A stable sort keeps the engines' order within each group.
        return all.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// The engines in `engines` that need `permission`.
    static func engines(_ engines: [HelperEngine], needing permission: EnginePermission) -> [HelperEngine] {
        engines.filter { $0.permissions.contains(permission) }
    }
}

/// What Settings shows for one or more engines: the permissions that they need,
/// whether iMCP Helper can run them, and what to do next.
@MainActor
@Observable
final class HelperAccessModel {
    /// What the model asks of macOS and iMCP Helper, which tests replace.
    struct Client {
        var permissionState: @MainActor (EnginePermission) async -> PermissionState
        /// Asks macOS for the permission, which can show its prompt.
        var requestPermission: @MainActor (EnginePermission) async throws -> Void
        var helperState: @MainActor () -> HomeHelperLocator.State
        /// Asks iMCP Helper for one engine's tools.
        var refreshTools: @MainActor (HelperEngine) async throws -> Void
        var register: @MainActor () async throws -> Void
        var restart: @MainActor () async throws -> Void
    }

    struct Row: Equatable, Identifiable {
        var permission: EnginePermission
        var state: PermissionState

        var id: EnginePermission { permission }

        /// What the row's button does, if it has one.
        var action: Action? {
            switch state {
            case .granted: nil
            case .denied: .openSettings(permission.settingsURL)
            case .notDetermined, .notChecked: .allow
            }
        }
    }

    enum Action: Equatable {
        case allow
        case openSettings(URL)
    }

    /// The line under the section.
    struct Note: Equatable {
        var text: String
        var isError = false
    }

    /// Set while an engine may have started without Full Disk Access.
    /// Stored, since granting it can make macOS reopen iMCP.
    static let needsRestartKey = "helperNeedsRestartForFullDiskAccess"

    private(set) var rows: [Row] = []
    private(set) var helperState: HomeHelperLocator.State?
    private(set) var isWorking = false
    private(set) var needsRestart: Bool
    /// Why the last action failed.
    private var failure: String?

    let engines: [HelperEngine]
    private let permissions: [EnginePermission]
    private let client: Client
    private let defaults: UserDefaults

    init(engines: [HelperEngine], client: Client, defaults: UserDefaults = .standard) {
        self.engines = engines
        permissions = HelperEngine.permissions(for: engines)
        self.client = client
        self.defaults = defaults
        needsRestart = defaults.bool(forKey: Self.needsRestartKey)
    }

    convenience init(engine: HelperEngine, client: Client, defaults: UserDefaults = .standard) {
        self.init(engines: [engine], client: client, defaults: defaults)
    }

    var note: Note? {
        if let failure { return Note(text: failure, isError: true) }
        switch helperState {
        case .notBundled:
            return Note(text: "This build of iMCP Pro doesn't include iMCP Pro Helper.")
        case .notRegistered:
            return Note(text: "iMCP Pro Helper is off, so its tools can't run.")
        case .needsApproval:
            return Note(text: "Allow iMCP Pro in System Settings > General > Login Items & Extensions.")
        case .registered, nil:
            break
        }
        if rows.contains(where: { $0.permission == .fullDiskAccess && $0.state != .granted }) {
            return Note(text: "In Full Disk Access, turn on iMCP Pro. Then restart iMCP Pro Helper.")
        }
        return needsRestart && !rows.isEmpty ? Note(text: "Restart iMCP Pro Helper to apply Full Disk Access.") : nil
    }

    /// Reads everything again, such as when the person comes back from System Settings.
    /// It asks for nothing and doesn't start the helper.
    func check() async {
        guard !isWorking else { return }
        await read()
    }

    func allow(_ permission: EnginePermission) async {
        await perform { try await self.client.requestPermission(permission) }
    }

    /// Asks the helper for the engines' tools.
    func refresh() async {
        await perform { try await self.refreshTools() }
    }

    /// Asks the helper for one engine's tools.
    func refresh(_ engine: HelperEngine) async {
        await perform { try await self.refreshTools([engine]) }
    }

    func register() async {
        await perform {
            try await self.client.register()
            try await self.refreshTools()
        }
    }

    /// Restarts the helper, which ends its engines, so that the next ones start with the permissions it has now.
    func restart() async {
        await perform {
            try await self.client.restart()
            self.setNeedsRestart(false)
            try await self.refreshTools()
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        failure = nil
        var actionFailure: String?
        do { try await action() } catch HomeService.SetupError.needsApproval {
            // The note says so, and the section offers Login Items.
        } catch {
            actionFailure = Self.message(for: error)
        }
        await read()
        failure = actionFailure
    }

    /// Asks only a registered helper, since a request registers it, which can open Login Items.
    private func refreshTools(_ only: [HelperEngine]? = nil) async throws {
        guard client.helperState() == .registered else { return }
        for engine in only ?? engines {
            do { try await client.refreshTools(engine) } catch let error as EngineError {
                throw EngineError("Couldn't list the tools. \(error.message)")
            }
        }
    }

    private func read() async {
        helperState = client.helperState()
        var next: [Row] = []
        for permission in permissions {
            next.append(Row(permission: permission, state: await client.permissionState(permission)))
        }
        rows = next
        if next.contains(where: { $0.permission == .fullDiskAccess && $0.state != .granted }) {
            setNeedsRestart(true)
        }
    }

    private func setNeedsRestart(_ value: Bool) {
        needsRestart = value
        defaults.set(value, forKey: Self.needsRestartKey)
    }

    /// The error in words that fit any service's pane. Some of Home's messages are about HomeKit.
    static func message(for error: Error) -> String {
        switch error as? HomeService.SetupError {
        case .notReady, .notAnswering: "iMCP Pro Helper isn't answering."
        case .outdatedHelper:
            "iMCP Pro Helper is from another version of iMCP Pro, even after iMCP Pro restarted it. Reinstall iMCP Pro."
        case .unsignedBuild: "This build of iMCP Pro isn't signed with a developer team, so it can't use iMCP Pro Helper."
        default: error.localizedDescription
        }
    }
}

/// Home access, which only iMCP Helper knows about,
/// and which macOS is asked for only when the person presses Allow.
@MainActor
@Observable
final class HomeAccessModel {
    /// What the model asks of iMCP Helper, which tests replace.
    struct Client {
        var helperState: @MainActor () -> HomeHelperLocator.State
        var status: @MainActor () async throws -> HomeXPCStatus
        /// Registers the helper if it isn't, and has it ask macOS.
        var allow: @MainActor () async throws -> HomeXPCStatus
        var restart: @MainActor () async throws -> Void
        /// Waits before the status is read again.
        var pause: @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    }

    enum Status: Equatable {
        case checking
        case notAllowed
        /// Allowed, with why HomeKit isn't ready if it isn't.
        case allowed(problem: String?)
        case denied
        /// iMCP Helper couldn't say.
        case unavailable(String)

        init(_ reply: HomeXPCStatus) {
            switch reply.access {
            case .notRequested: self = .notAllowed
            case .denied: self = .denied
            case .allowed:
                self = .allowed(problem: reply.homeKitReady ? nil : reply.detail ?? "HomeKit is still loading.")
            case .checking, nil: self = .checking
            }
        }

        /// Whether a later read can answer differently with nothing for the person to do.
        fileprivate var isSettling: Bool {
            switch self {
            case .checking, .allowed(problem: .some): true
            default: false
            }
        }
    }

    private(set) var status = Status.checking
    private(set) var isWorking = false

    private let client: Client
    private let attempts: Int

    init(client: Client, attempts: Int = 60) {
        self.client = client
        self.attempts = attempts
    }

    /// Reads Home access. It asks macOS for nothing, and asks the helper only once it is registered.
    func check() async {
        guard !isWorking else { return }
        guard client.helperState() == .registered else {
            status = .notAllowed
            return
        }
        await follow(client.status)
    }

    func allow() async {
        await work(client.allow)
    }

    /// Restarts the helper, which picks up access that was turned on in System Settings.
    func restart() async {
        await work {
            try await self.client.restart()
            return try await self.client.status()
        }
    }

    private func work(_ first: @MainActor () async throws -> HomeXPCStatus) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        status = .checking
        await follow(first)
    }

    /// Reads until the answer settles, for a while, since the prompt and HomeKit take time.
    private func follow(_ first: @MainActor () async throws -> HomeXPCStatus) async {
        for attempt in 1 ... attempts {
            do {
                if attempt == 1 {
                    status = Status(try await first())
                } else {
                    status = Status(try await client.status())
                }
            } catch HomeService.SetupError.needsApproval {
                // Login Items is open. Allow works once the helper is approved there.
                status = .notAllowed
                return
            } catch {
                status = .unavailable(HelperAccessModel.message(for: error))
                return
            }
            guard status.isSettling, attempt < attempts else { return }
            do { try await client.pause() } catch { return }
        }
    }
}

extension HomeService {
    /// Stops iMCP Helper, which ends the engines that it runs, and registers it again.
    /// The next request starts it.
    func restartHelper() async throws {
        try await unregister()
        try register()
    }
}
